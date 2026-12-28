"""Identity service tests; every profile and byte of content here is synthetic."""
import _isolation  # noqa: F401
import hashlib
import json
import stat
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

    def test_missing_and_empty_are_distinct_and_undo_restores_each(self):
        api = self.service()
        path = self.a / "memories/USER.md"
        path.unlink()
        missing = api.read()["user"]
        self.assertFalse(missing["exists"])
        self.assertEqual(missing["revision"], digest(""))
        api.entry("user", "add", text="First fact")
        self.assertEqual(api.undo("user")["user"], missing)
        self.assertFalse(path.exists())
        path.touch()
        empty = api.read()["user"]
        self.assertTrue(empty["exists"])
        self.assertEqual(empty["revision"], missing["revision"])
        api.entry("user", "add", text="First fact")
        self.assertEqual(api.undo("user")["user"], empty)
        self.assertEqual(path.read_bytes(), b"")
        voice = self.a / "SOUL.md"
        voice.unlink()
        original = api.read()["personality"]
        self.assertFalse(original["exists"])
        api.personality("First voice", original["revision"])
        self.assertEqual(api.undo("personality")["personality"], original)
        self.assertFalse(voice.exists())

    def test_separator_and_duplicate_entries(self):
        api = self.service()
        text = "A § sign is fine."
        doc = api.entry("memory", "add", text=text)
        self.assertEqual(doc, api.entry("memory", "add", text=text))
        for invalid in ("§", "Before\n§\nAfter", "Before\r\n§\r\nAfter", "\ufeffPrivate text"):
            err = self.error("blocked", api.entry, "memory", "add", text=invalid)
            self.assertNotIn(invalid, str(err))
        self.assertEqual(doc, api.read())
        doc = api.entry("memory", "replace", digest("Fact for a"), text)
        self.assertEqual(doc["memory"]["entries"], [{"text": text, "id": digest(text)}])
        self.assertEqual((self.a / "memories/MEMORY.md").read_text(), text)
        self.assertEqual([e["text"] for e in api.undo("memory")["memory"]["entries"]], ["Fact for a", text])
        self.assertEqual(api.undo("memory")["memory"]["entries"][0]["text"], "Fact for a")

    def test_native_pin_refuses_same_substring_after_bot_changes_entry(self):
        api = self.service()
        path = self.a / "memories/MEMORY.md"
        store = api.api.memory.MemoryStore
        native_remove = store.remove
        current = "Fact for a, amended by the bot"

        def race(*args, **kwargs):
            path.write_text(current)
            return native_remove(*args, **kwargs)

        with patch.object(store, "remove", race):
            err = self.error("gone", api.entry, "memory", "remove", digest("Fact for a"))
        self.assertEqual(path.read_text(), current)
        self.assertEqual(err.details["identity"], api.read())
        self.assertFalse(api.read()["undo"]["memory"])

    def test_undo_twice_then_refuse_when_bot_has_written(self):
        api = self.service()
        before = api.read()["memory"]
        one = api.entry("memory", "add", text="First fact")
        api.entry("memory", "add", text="Second fact")
        self.assertEqual(api.undo("memory"), one)
        self.assertEqual(api.undo("memory")["memory"], before)
        self.error("nothing_to_undo", api.undo, "memory")
        api.entry("memory", "add", text="Third fact")
        (self.a / "memories/MEMORY.md").write_text("Changed by the bot")
        err = self.error("conflict", api.undo, "memory")
        self.assertEqual(err.details["identity"], api.read())

    def test_crlf_unicode_and_exact_snapshot_restore(self):
        api = self.service()
        path = self.a / "memories/MEMORY.md"
        raw = "\ufeff🪶 مرحبا\r\n§\r\nSecond line\r\n"
        path.write_bytes(raw.encode())
        doc = api.read()
        self.assertEqual(doc["memory"]["revision"], digest(raw))
        self.assertEqual(doc["memory"]["entries"][0], {"text": "🪶 مرحبا", "id": digest("🪶 مرحبا")})
        changed = api.entry("memory", "replace", digest("🪶 مرحبا"), "🦉 العربية\r\nLine two")
        expected = "🦉 العربية\nLine two\n§\nSecond line"
        self.assertEqual(changed["memory"]["used"], len(expected))
        restored = api.undo("memory")
        self.assertEqual(restored["memory"], doc["memory"])
        self.assertEqual(path.read_bytes(), raw.encode())
        new_voice = "صوت 🦉\r\nSecond line\r\n"
        changed = api.personality(new_voice, restored["personality"]["revision"])
        self.assertEqual(changed["personality"]["text"], new_voice)
        self.assertEqual(changed["personality"]["revision"], digest(new_voice))
        self.assertEqual(changed["personality"]["used"], len("صوت 🦉\nSecond line"))

    def test_disabled_store_is_editable_and_provider_is_named_not_loaded(self):
        (self.a / "config.yaml").write_text("memory:\n  memory_enabled: false\n  user_profile_enabled: false\n"
                                             "  provider: fixture-provider\n  memory_char_limit: 80\n"
                                             "context_file_max_chars: 90\n")
        api = self.service()
        before = api.read()
        self.assertEqual(before["personality"]["limit"], 90)
        self.assertEqual(before["memory"]["limit"], 80)
        self.assertTrue(self.service(self.b).read()["memory"]["enabled"])
        for section in identity.MEMORIES:
            doc = api.entry(section, "add", text="Another fact")
            self.assertFalse(doc[section]["enabled"])
            self.assertEqual(doc[section]["external_provider"], "fixture-provider")
            self.assertEqual(doc[section]["entries"][-1]["text"], "Another fact")

    def test_over_budget_allows_recovery_but_not_growth(self):
        (self.a / "config.yaml").write_text("memory:\n  memory_char_limit: 6\ncontext_file_max_chars: 6\n")
        path = self.a / "memories/MEMORY.md"
        path.write_text("The long fact\n§\nShort")
        api = self.service()
        old = api.read()
        self.assertGreater(old["memory"]["used"], old["memory"]["limit"])
        err = self.error("over_limit", api.entry, "memory", "add", text="New")
        self.assertEqual(err.details, {"used": 27, "limit": 6, "over": 21})
        self.error("over_limit", api.entry, "memory", "replace", digest("Short"), "Longer")
        shorter = api.entry("memory", "replace", digest("The long fact"), "Still long")
        self.assertGreater(shorter["memory"]["used"], 6)
        self.assertLess(shorter["memory"]["used"], old["memory"]["used"])
        removed = api.entry("memory", "remove", digest("Still long"))
        self.assertEqual(removed["memory"]["used"], 5)
        self.assertEqual(api.undo("memory")["memory"], shorter["memory"])
        self.assertEqual(api.undo("memory")["memory"], old["memory"])
        self.assertFalse(list(path.parent.glob("MEMORY.md.bak.*")))
        shorter_voice = api.personality("Shorter!", old["personality"]["revision"])
        self.assertEqual(shorter_voice["personality"]["used"], 8)
        self.error("over_limit", api.personality, "Much longer", shorter_voice["personality"]["revision"])

    def test_history_is_private_pruned_per_bot_and_keeps_undo_snapshots(self):
        api = self.service()
        doc = api.read()
        for index in range(23):
            doc = api.personality(f"Voice {index}", doc["personality"]["revision"])
        api.entry("user", "add", text="Separate section")
        api.undo("personality")
        history = json.loads(api.history_path.read_text())
        self.assertEqual(stat.S_IMODE(api.history_path.stat().st_mode), 0o600)
        self.assertEqual(len(history), 20)
        self.assertEqual(history[0]["before"]["text"], "Voice 4")
        self.assertEqual(history[-1]["kind"], "undo")
        self.assertEqual(history[-1]["before"]["text"], "Voice 22")
        self.assertFalse(self.service(self.b).history_path.exists())

    def test_soul_permissions_preserved_and_symlink_never_followed(self):
        api = self.service()
        soul = self.a / "SOUL.md"
        soul.chmod(0o640)
        rev = api.read()["personality"]["revision"]
        doc = api.personality("Local voice", rev)
        self.assertEqual(stat.S_IMODE(soul.stat().st_mode), 0o640)
        other = self.b / "SOUL.md"
        soul.unlink()
        soul.symlink_to(other)
        with self.assertRaises(OSError):
            api.personality("Must not land", doc["personality"]["revision"])
        with self.assertRaises(OSError):
            api.undo("personality")
        self.assertTrue(soul.is_symlink())
        self.assertEqual(other.read_text(), "Voice of b\n")
