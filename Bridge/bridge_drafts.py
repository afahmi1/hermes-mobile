"""Composer drafts mirrored from the phone: the backup copy that outlives the phone itself.

The phone's own disk holds the primary copy. Each phone pushes its unsent draft here shortly after typing pauses
and when it leaves the foreground, and deletes it here only once the message was sent and confirmed or the person
discarded it. Signing out, re-pairing (a new token) or replacing the phone leaves the copy in place.

Layout: STATE_DIR/drafts/ (0700) / <owner bucket digest>/ (0700) / <scope digest>.json (0600), written atomically.
A bucket is who may read a draft back:
  - "owner"            every owner-scope token (the Mac's owner, on any phone they sign in with);
  - "install:<id>"     a phone's stable install id (X-HM-Install header), which survives re-pairing;
  - "device:<did>"     the token's device id, for a client that sends no install id.
A scope is the chat ("<bot>|session/<id>", "<bot>|new"), chosen by the phone. Drafts expire only after
EXPIRE_DAYS untouched; there is no short timer.
"""
import hashlib
import json
import os
import re
import threading
import time
from pathlib import Path

MAX_DRAFT_BYTES = 1024 * 1024
EXPIRE_DAYS = 90
MAX_SCOPE = 300
MAX_PASTES = 200
MAX_ATTACHMENTS = 100
PRUNE_EVERY = 3600.0
_INSTALL = re.compile(r"[0-9a-f]{32,64}")
_ATTACHMENT_KEYS = ("filename", "mime", "size", "sha256", "localFile")

_lock = threading.Lock()
_last_prune = {}


class DraftError(Exception):
    def __init__(self, message, status=400, code="bad_request"):
        super().__init__(message)
        self.status, self.code = status, code


def bucket(claims, owner, install=None):
    """Who a draft belongs to. Owner tokens share one bucket; others use the phone's install id, else the device."""
    if owner:
        return "owner"
    ident = (install or "").strip().lower()
    if _INSTALL.fullmatch(ident):
        return "install:" + ident
    did = str((claims or {}).get("did") or "")
    if not did:
        raise DraftError("This sign-in has no device id.", 400, "no_device")
    return "device:" + did


def _digest(value):
    return hashlib.sha256(value.encode()).hexdigest()[:40]


def clean_scope(raw):
    if not isinstance(raw, str) or not raw or len(raw) > MAX_SCOPE or any(ord(c) < 32 or ord(c) == 127 for c in raw):
        raise DraftError("Bad draft scope.", 400, "bad_scope")
    return raw


def _clean_pastes(raw):
    if raw is None:
        return []
    if not isinstance(raw, list) or len(raw) > MAX_PASTES:
        raise DraftError("Bad pasted text.", 400, "bad_pastes")
    out = []
    for p in raw:
        if not isinstance(p, dict) or not isinstance(p.get("text", ""), str):
            raise DraftError("Bad pasted text.", 400, "bad_pastes")
        out.append(p)
    return out


def _clean_attachments(raw):
    """Attachments ride as references only: the file stays on the phone, never inline bytes."""
    if raw is None:
        return []
    if not isinstance(raw, list) or len(raw) > MAX_ATTACHMENTS:
        raise DraftError("Bad attachments.", 400, "bad_attachments")
    out = []
    for a in raw:
        if not isinstance(a, dict):
            raise DraftError("Bad attachments.", 400, "bad_attachments")
        out.append({k: a[k] for k in _ATTACHMENT_KEYS if k in a and isinstance(a[k], (str, int))})
    return out


class Drafts:
    def __init__(self, state_dir, clock=time.time):
        self.root = Path(state_dir) / "drafts"
        self.clock = clock
        self.root.mkdir(mode=0o700, parents=True, exist_ok=True)
        os.chmod(self.root, 0o700)

    def _folder(self, owner_bucket, create=False):
        folder = self.root / _digest("bucket|" + owner_bucket)
        if create:
            folder.mkdir(mode=0o700, exist_ok=True)
        return folder

    def _file(self, owner_bucket, scope, create=False):
        return self._folder(owner_bucket, create) / (_digest("scope|" + scope) + ".json")

    def _expired(self, record, mtime):
        touched = max(float(record.get("updated") or 0), mtime)
        return self.clock() - touched > EXPIRE_DAYS * 86400

    def _load(self, path):
        try:
            mtime = path.stat().st_mtime
            record = json.loads(path.read_text("utf-8"))
        except (OSError, ValueError):
            return None
        if not isinstance(record, dict):
            return None
        if self._expired(record, mtime):
            try:
                path.unlink()
            except OSError:
                pass
            return None
        return record

    def get(self, owner_bucket, scope):
        self.prune()
        return self._load(self._file(owner_bucket, clean_scope(scope)))

    def list(self, owner_bucket):
        self.prune()
        folder = self._folder(owner_bucket)
        rows = []
        if not folder.is_dir():
            return rows
        for path in sorted(folder.glob("*.json")):
            record = self._load(path)
            if record:
                rows.append({"scope": record.get("scope"), "updated": record.get("updated"),
                             "edited": record.get("edited"), "chars": len(record.get("text") or "")})
        return sorted(rows, key=lambda r: -(r["updated"] or 0))

    def put(self, owner_bucket, body, device=None):
        """Save a draft. Returns (record, stale): `stale` when a newer edit is already stored, which is kept."""
        scope = clean_scope(body.get("scope"))
        text = body.get("text", "")
        if not isinstance(text, str):
            raise DraftError("Bad draft text.", 400, "bad_text")
        edited = body.get("edited")
        if edited is not None and (isinstance(edited, bool) or not isinstance(edited, (int, float))):
            raise DraftError("Bad edit time.", 400, "bad_edited")
        now = self.clock()
        record = {"scope": scope, "text": text, "pastes": _clean_pastes(body.get("pastes")),
                  "attachments": _clean_attachments(body.get("attachments")),
                  "edited": float(edited) if edited is not None else now, "updated": now}
        if device:
            record["device"] = str(device)[:60]
        data = json.dumps(record, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        if len(data) > MAX_DRAFT_BYTES:
            raise DraftError("This draft is too big to back up on the Mac (1 MB limit). It is still on the phone.",
                             413, "too_large")
        with _lock:
            path = self._file(owner_bucket, scope, create=True)
            current = self._load(path)
            if current and float(current.get("edited") or 0) > record["edited"]:
                return current, True
            tmp = path.with_name(path.name + ".%d.tmp" % threading.get_ident())
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            try:
                with os.fdopen(fd, "wb") as f:
                    f.write(data)
                    f.flush()
                    os.fsync(f.fileno())
                os.chmod(tmp, 0o600)
                os.replace(tmp, path)
            except BaseException:
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
                raise
        return record, False

    def delete(self, owner_bucket, scope, before=None):
        """Remove a draft. With `before` (an edit time), a newer edit stored since then is kept, so a late delete
        from one phone never wipes what was typed afterwards. Returns True when something was removed."""
        path = self._file(owner_bucket, clean_scope(scope))
        with _lock:
            current = self._load(path)
            if current is None:
                return False
            if before is not None and float(current.get("edited") or 0) > float(before):
                return False
            try:
                path.unlink()
                return True
            except FileNotFoundError:
                return False

    def prune(self, force=False):
        """Drop drafts untouched for EXPIRE_DAYS. Runs at most once an hour per store."""
        key = str(self.root)
        now = self.clock()
        if not force and now - _last_prune.get(key, 0) < PRUNE_EVERY:
            return 0
        _last_prune[key] = now
        removed = 0
        for path in self.root.glob("*/*.json"):
            try:
                mtime = path.stat().st_mtime
                record = json.loads(path.read_text("utf-8"))
                if isinstance(record, dict) and self._expired(record, mtime):
                    path.unlink()
                    removed += 1
            except (OSError, ValueError):
                continue
        return removed
