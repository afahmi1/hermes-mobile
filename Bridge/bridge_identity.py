"""Owner identity editing; Hermes owns memory parsing, locking and persistence."""
from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import dataclass
import hashlib
from inspect import signature
import io
import json
import os
from pathlib import Path
import re
import stat
import threading
from types import SimpleNamespace
from weakref import WeakValueDictionary

FEATURE = "bot_identity_v1"
ROUTE = re.compile(r"^/m/manage/bots/[^/]+/identity(?:/|$)")
MAX_BODY = 4 * 1024 * 1024  # JSON escapes, including surrogate pairs, for Hermes's 500K dynamic cap.
MEMORIES = ("user", "memory")
SECTIONS = (*MEMORIES, "personality")
HISTORY_LIMIT = 20
_LOCKS = WeakValueDictionary()
_LOCKS_GUARD = threading.Lock()


class IdentityError(Exception):
    def __init__(self, status, code, message, **details):
        super().__init__(message)
        self.status, self.code, self.details = status, code, details


def unavailable():
    return IdentityError(503, "unavailable", "Bot identity editing is unavailable with this Hermes version.")


def load_api():
    # Optional imports: a Hermes upgrade must not break unrelated bridge routes.
    from agent.memory_provider import is_core_memory_provider
    from agent.prompt_builder import _get_context_file_max_chars
    from bots.roster_probe import strip_legacy_protocol
    from hermes_cli.config import load_config_readonly
    from hermes_constants import reset_hermes_home_override, set_hermes_home_override
    from tools import memory_tool
    from utils import atomic_write_text

    store = memory_tool.MemoryStore
    # Validate the calls/override seams without opening any profile documents.
    # Import success alone cannot detect an older replace that lacks matched_entry.
    for fn, args, kwargs in (
        (store, (2200, 1375), {"memory_enabled": True, "user_profile_enabled": True}),
        (store.add, (None, "memory", ""), {}),
        (store.replace, (None, "memory", "", ""), {"matched_entry": ""}),
        (store.remove, (None, "memory", ""), {"matched_entry": ""}),
        (store.target_enabled, (None, "memory"), {}),
        (store._char_limit, (None, "memory"), {}),
        (store._path_for, ("memory",), {}),
        (store._parse_entries, ("",), {}),
        (store._mutate, (None, "memory", None), {"skip_drift": True}),
        (store._file_lock, (None,), {}),
        (store._read_raw_checked, (None,), {}),
        (store._write_file, (None, []), {}),
        (memory_tool.get_builtin_memory_config, ({},), {}),
        (memory_tool.get_builtin_memory_store_flags, ({},), {}),
        (load_config_readonly, (), {}),
        (is_core_memory_provider, (None,), {}),
        (strip_legacy_protocol, ("",), {}),
        (_get_context_file_max_chars, (), {}),
        (set_hermes_home_override, (None,), {}),
        (reset_hermes_home_override, (None,), {}),
        (atomic_write_text, (None, ""), {"mode": 0o600, "fsync_dir": True}),
        (atomic_write_text, (None, ""), {"preserve_mode": True, "create_mode": 0o644}),
    ):
        signature(fn).bind(*args, **kwargs)
    if (not isinstance(memory_tool.ENTRY_DELIMITER, str) or not memory_tool.ENTRY_DELIMITER
            or not isinstance(memory_tool.FAILURE_CLASS, ContextVar)):
        raise TypeError("Unsupported Hermes memory API.")

    return SimpleNamespace(memory=memory_tool, get_config=load_config_readonly,
                           core_provider=is_core_memory_provider, soul_limit=_get_context_file_max_chars,
                           set_home=set_hermes_home_override, reset_home=reset_hermes_home_override,
                           write=atomic_write_text, strip_legacy_soul=strip_legacy_protocol)


def available():
    try:
        load_api()
        return True
    except Exception:
        return False


def _hash(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


@dataclass(frozen=True)
class Snapshot:
    exists: bool
    text: str

    def stamp(self):
        return {"exists": self.exists, "revision": _hash(self.text)}


def _snapshot(path):
    # Do not read another profile (or arbitrary files) through a symlink. The
    # nonblocking open also prevents a FIFO in a profile from hanging a handler.
    try:
        if path.is_symlink():
            raise OSError("Not a regular identity file.")
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))
    except FileNotFoundError:
        return Snapshot(False, "")
    with os.fdopen(fd, "rb") as handle:
        if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
            raise OSError("Not a regular identity file.")
        return Snapshot(True, handle.read().decode("utf-8"))


def _logical_text(text):
    return io.StringIO(text, newline=None).read()


class Identity:
    def __init__(self, bot, home, state_dir, api=None):
        self.bot, self.home = bot, Path(home)
        self.history_path = Path(state_dir) / "identity" / bot / "history.json"
        try:
            self.api = api if api is not None else load_api()
        except Exception:
            raise unavailable() from None
        with _LOCKS_GUARD:
            self.lock = _LOCKS.setdefault(self.home.resolve(), threading.RLock())

    @contextmanager
    def _scoped(self):
        with self.lock:
            if self.home.is_symlink() or (self.home / "memories").is_symlink():
                raise OSError("Identity directories must not be symlinks.")
            token = self.api.set_home(self.home)
            try:
                yield
            finally:
                self.api.reset_home(token)

    @property
    def _delimiter(self):
        return self.api.memory.ENTRY_DELIMITER

    def _store(self):
        memory = self.api.memory
        config = self.api.get_config()
        cfg = memory.get_builtin_memory_config(config)
        enabled, user_enabled = memory.get_builtin_memory_store_flags(config)
        store = memory.MemoryStore(int(cfg.get("memory_char_limit", 2200)), int(cfg.get("user_char_limit", 1375)),
                                   memory_enabled=enabled, user_profile_enabled=user_enabled)
        provider = cfg.get("provider")
        return store, None if self.api.core_provider(provider) else str(provider).strip()

    def _path(self, section):
        if section == "personality":
            return self.home / "SOUL.md"
        return self.api.memory.MemoryStore._path_for(section)

    def _entries(self, store, snapshot):
        # Same BOM and universal-newline decoding as Hermes's _read_raw_checked,
        # from the exact same snapshot used for the revision. Parsing is Hermes's.
        raw = _logical_text(snapshot.text.removeprefix("\ufeff"))
        return list(dict.fromkeys(store._parse_entries(raw)))

    def _history(self):
        snapshot = _snapshot(self.history_path)
        return json.loads(snapshot.text) if snapshot.exists else []

    @staticmethod
    def _undo_index(history, section):
        return next((i for i in reversed(range(len(history)))
                     if history[i]["section"] == section and history[i]["kind"] == "edit"
                     and not history[i].get("undone")), None)

    def _save_history(self, history):
        self.history_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.api.write(self.history_path, json.dumps(history, ensure_ascii=False), mode=0o600, fsync_dir=True)

    def _change(self, section, before, after, write, undo_index=None):
        if before == after:
            return
        history = self._history()
        updated = history.copy()
        if undo_index is not None:
            updated[undo_index] = dict(updated[undo_index], undone=True)
        updated.append({"section": section, "kind": "edit" if undo_index is None else "undo",
                        "before": {"exists": before.exists, "text": before.text}, "after": after.stamp()})
        self._save_history(updated[-HISTORY_LIMIT:])
        try:
            if _snapshot(self._path(section)) == before:
                write()
                return
        except Exception:
            # Don't keep an undo for a refused write. If the write landed before an
            # error (e.g. directory fsync), don't throw away the only prior snapshot.
            if _snapshot(self._path(section)) != after:
                self._save_history(history)
            raise
        self._save_history(history)
        raise self._changed("conflict", "This section changed while it was being saved.")

    def read(self):
        with self._scoped():
            return self._document()

    def _document(self):
        store, provider = self._store()
        doc = {"bot": self.bot}
        for section in MEMORIES:
            snapshot = _snapshot(self._path(section))
            entries = self._entries(store, snapshot)
            doc[section] = dict(snapshot.stamp(), enabled=store.target_enabled(section),
                                used=len(self._delimiter.join(entries)), limit=store._char_limit(section),
                                external_provider=provider, entries=[{"id": _hash(e), "text": e} for e in entries])
        soul = _snapshot(self._path("personality"))
        doc["personality"] = dict(soul.stamp(), text=soul.text, used=self._soul_used(soul.text),
                                  limit=self.api.soul_limit())
        history = self._history()
        doc["undo"] = {section: self._undo_index(history, section) is not None for section in SECTIONS}
        return doc

    def _changed(self, code, message):
        return IdentityError(409, code, message, identity=self._document())

    @staticmethod
    def _over_limit(used, limit):
        return IdentityError(409, "over_limit", "This edit would put the section over its character limit.",
                             used=used, limit=limit, over=used - limit)

    @staticmethod
    def _text(value):
        if not isinstance(value, str) or not value.strip():
            raise IdentityError(400, "empty", "Enter some text before saving.")
        try:
            value.encode("utf-8")
        except UnicodeEncodeError:
            raise IdentityError(400, "empty", "Enter valid Unicode text before saving.") from None
        return value

    def entry(self, section, action, entry_id=None, text=None):
        with self._scoped():
            path = self._path(section)
            store, _ = self._store()
            old = None
            if action != "add":
                old = next((e for e in self._entries(store, _snapshot(path)) if _hash(e) == entry_id), None)
                if old is None:
                    raise self._changed("gone", "That entry is no longer there.")
            if action != "remove":
                text = _logical_text(self._text(text)).strip()
                if self._delimiter in f"\n{text}\n":
                    raise IdentityError(422, "blocked", "An entry cannot contain a line with only the section separator.")
                if text.startswith("\ufeff"):
                    raise IdentityError(422, "blocked", "An entry cannot start with a byte order mark.")
            self._edit_entry(store, section, action, old, text)
            return self._document()

    def _edit_entry(self, store, section, action, old, text):
        service, delimiter = self, self._delimiter
        api = self.api.memory
        attempted = None
        locked_before = None

        class JournaledStore(type(store)):
            # The native mutation still owns its lock, reload, pinning, scan,
            # limit check and writer. These hooks bracket its write with history.
            def _read_raw_checked(self, target_path):
                nonlocal locked_before
                locked_before = _snapshot(target_path)
                return _logical_text(locked_before.text.removeprefix("\ufeff")), True

            def _mutate(self, target, mutate, *, skip_drift=False):
                shortening = action == "replace" and len(text) < len(old)

                def edit(entries, limit):
                    nonlocal attempted
                    if action == "add":
                        attempted = (len(delimiter.join(entries + [text])), limit)
                    elif action == "replace" and old in entries:
                        if old == text:
                            return {"success": True}
                        attempted = (len(delimiter.join([text if e == old else e for e in entries])), limit)
                    # Native replace rejects even a strict reduction above a newly
                    # lowered cap. Allow only a pinned, shorter replacement; the
                    # original (including any glued text) is journaled verbatim.
                    if shortening:
                        limit = max(limit, len(delimiter.join(entries)) - 1)
                    result = mutate(entries, limit)
                    if isinstance(result, dict) and api.FAILURE_CLASS.get() == "over_budget":
                        # Report the native budget refusal; a rejected write needs no drift backup.
                        api.FAILURE_CLASS.set("other")
                    return result

                # Pinned deletes and strict reductions get an exact, private bridge
                # snapshot instead of Hermes's extra, default-umask drift backup.
                return super()._mutate(target, edit, skip_drift=skip_drift or shortening or action == "remove")

            def _write_file(self, target_path, entries):
                # Hermes presents an order-preserving set of facts. Don't put
                # duplicates on disk when replacing one fact with another.
                entries = list(dict.fromkeys(entries))
                after = Snapshot(True, delimiter.join(entries))
                native_write = super()._write_file
                service._change(section, locked_before, after, lambda: native_write(target_path, entries))

        edit_store = JournaledStore(store._char_limit("memory"), store._char_limit("user"))
        token = api.FAILURE_CLASS.set("other")
        try:
            if action == "add":
                result = edit_store.add(section, text)
            elif action == "replace":
                result = edit_store.replace(section, old, text, matched_entry=old)
            else:
                result = edit_store.remove(section, old, matched_entry=old)
            failure = api.FAILURE_CLASS.get()
        finally:
            api.FAILURE_CLASS.reset(token)
        if result.get("success"):
            return
        if failure in ("stale_entry", "no_match"):
            raise self._changed("gone", "That entry is no longer there.")
        if failure == "scan_blocked":
            raise IdentityError(422, "blocked", "Hermes refused this memory text in its safety scan.")
        if attempted and attempted[0] > attempted[1]:
            raise self._over_limit(*attempted)
        raise IdentityError(500, "failed", "Hermes could not save this entry.")

    def _soul_used(self, text):
        return len(self.api.strip_legacy_soul(_logical_text(text).strip()).strip())

    def _write_soul(self, path, text):
        self.api.write(path, text, preserve_mode=True, create_mode=0o644)

    def personality(self, text, revision):
        text = self._text(text)
        with self._scoped():
            path = self._path("personality")
            before = _snapshot(path)
            if before.stamp()["revision"] != revision:
                raise self._changed("conflict", "Personality changed since you opened it.")
            limit = self.api.soul_limit()
            used = self._soul_used(text)
            if used > limit and used >= self._soul_used(before.text):
                raise self._over_limit(used, limit)
            self._change("personality", before, Snapshot(True, text), lambda: self._write_soul(path, text))
            return self._document()

    def undo(self, section):
        with self._scoped():
            path = self._path(section)
            # Memory undos share the native lock with live bot tool writes.
            with self.api.memory.MemoryStore._file_lock(path):
                history = self._history()
                index = self._undo_index(history, section)
                if index is None:
                    raise IdentityError(409, "nothing_to_undo", "There is no phone edit to undo in this section.")
                record = history[index]
                before = _snapshot(path)
                if before.stamp() != record["after"]:
                    raise self._changed("conflict", "This section changed after the last phone edit.")
                previous = Snapshot(**record["before"])

                def restore():
                    if not previous.exists:
                        path.unlink()
                    elif section == "personality":
                        self._write_soul(path, previous.text)
                    else:
                        # Hermes joins a one-item list verbatim. Undo is a file
                        # snapshot restore, not a new fact or a reserialization.
                        self.api.memory.MemoryStore._write_file(path, [previous.text])

                self._change(section, before, previous, restore, undo_index=index)
            return self._document()
