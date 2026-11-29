"""Phone-turn markers and the `prometheus-phone` Hermes plugin that reads them.

Hermes can't tell a phone turn from a desktop one: the bridge resumes desktop and CLI chats too, and the system
prompt's platform hint describes the desktop app there. So the bridge leaves a marker for every turn it submits,
and the plugin (``hermes_plugin/prometheus-phone``) adds a short "you're writing for a phone" note to that turn's
user message through Hermes's ``pre_llm_call`` hook.

Markers: ``<hermes root>/mobile/phone-turns/<session id>.<turn key>.json`` (0600, written atomically), one per
session id the turn may run under (the id the phone named, the canonical one, the stored one). One file per turn,
so a queued message's marker outlives the reply ahead of it. Written before ``prompt.submit``, refreshed while a
queued turn waits, deleted when the turn ends however it ends. The plugin ignores markers past ``expires``.

Also the installer's half (``python bridge_phone_context.py install``) and the doctor's check. Stdlib only, apart
from PyYAML (which Hermes ships) to read config.yaml.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

PLUGIN_NAME = "prometheus-phone"
PLUGIN_SOURCE = Path(__file__).resolve().parent / "hermes_plugin" / PLUGIN_NAME
PLUGIN_FILES = ("plugin.yaml", "__init__.py")
TTL = 15 * 60  # refreshed every 20 s while a queued turn waits, so a long wait never lets it lapse
_SAFE = re.compile(r"[A-Za-z0-9_.\-]{1,200}")
_KEY = re.compile(r"[A-Za-z0-9_\-]{1,80}")
DEVICE_NAME = None  # set by the bridge: device id -> the phone's name, recorded in the marker for diagnosis


def root_of(home) -> Path:
    home = Path(home)
    return home.parent.parent if home.parent.name == "profiles" else home


# Tests point this somewhere private; the plugin reads the same variable when it is set in Hermes's environment.
DIR_ENV = "HM_PHONE_TURNS_DIR"


def marker_dir(home) -> Path | None:
    """Where Hermes's plugin looks: the Hermes root's mobile folder. None when ``home`` is no Hermes home (nobody
    would read a marker there)."""
    override = os.environ.get(DIR_ENV)
    if override:
        return Path(override)
    root = root_of(home)
    return root / "mobile" / "phone-turns" if (root / "config.yaml").is_file() else None


def _ids(*sids):
    out = []
    for sid in sids:
        sid = str(sid or "")
        if sid and _SAFE.fullmatch(sid) and sid not in out:
            out.append(sid)
    return out


def _write(path: Path, payload: dict):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".tmp-", suffix=".json")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(payload, f)
        if os.name == "posix":
            os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def prune(directory: Path, now: float | None = None):
    """Drop markers past their expiry (a bridge that died mid-turn leaves them behind) and unreadable ones."""
    now = time.time() if now is None else now
    try:
        entries = list(os.scandir(directory))
    except OSError:
        return
    for entry in entries:
        try:
            if entry.name.startswith(".tmp-"):
                if now - entry.stat().st_mtime > 60:
                    os.unlink(entry.path)
                continue
            if not entry.name.endswith(".json"):
                continue
            try:
                expires = float(json.loads(Path(entry.path).read_text(encoding="utf-8"))["expires"])
            except (ValueError, KeyError, TypeError):
                expires = entry.stat().st_mtime + TTL
            if expires < now - 60:
                os.unlink(entry.path)
        except OSError:
            pass


def mark(turn, *sids, key=None):
    """Mark (or refresh) ``turn`` as a phone turn for each session id. Never raises: a marker that can't be
    written only costs the agent its phone note."""
    try:
        key = key or getattr(turn, "phone_key", None) or getattr(turn, "id", "")
        if not _KEY.fullmatch(str(key)):
            return
        turn.phone_key = key
        directory = marker_dir(turn.home)
        if directory is None:
            return
        now = time.time()
        if not hasattr(turn, "phone_device"):  # looked up once per turn, not on every refresh
            turn.phone_device = None
            if DEVICE_NAME and getattr(turn, "device_id", None):
                try:
                    turn.phone_device = DEVICE_NAME(turn.device_id)
                except Exception:
                    pass
        device = turn.phone_device
        marks = getattr(turn, "phone_marks", None)
        if marks is None:
            marks = turn.phone_marks = set()
        known = getattr(turn, "phone_sids", None) or []
        turn.phone_sids = _ids(*known, *sids)
        for sid in turn.phone_sids:
            path = directory / ("%s.%s.json" % (sid, key))
            payload = {"session_id": sid, "turn": key, "created": now, "expires": now + TTL}
            if device:
                payload["device"] = str(device)[:80]
            _write(path, payload)
            marks.add(path)
        if not getattr(turn, "phone_pruned", False):
            turn.phone_pruned = True
            prune(directory, now)
    except Exception:
        pass


def refresh(turn):
    """Push a waiting turn's markers forward (no-op for a turn that has none)."""
    if getattr(turn, "phone_marks", None):
        mark(turn)


def clear(turn):
    """Remove the turn's markers. Never raises."""
    marks = getattr(turn, "phone_marks", None) or set()
    for path in list(marks):
        try:
            path.unlink()
        except FileNotFoundError:
            pass
        except OSError:
            continue
        marks.discard(path)


class Holder:
    """Markers for a send that has no Turn yet (a queued follow-up before Hermes admits it)."""

    def __init__(self, home, device_id, key):
        self.home, self.device_id, self.phone_key = home, device_id, key
        self.phone_sids, self.phone_marks = [], set()


def adopt(turn, holder):
    """Hand a holder's markers to the Turn that now owns the send, so the Turn's end removes them."""
    turn.phone_key, turn.phone_sids, turn.phone_marks = holder.phone_key, list(holder.phone_sids), holder.phone_marks
    if hasattr(holder, "phone_device"):
        turn.phone_device = holder.phone_device


# ── Installing the plugin into Hermes ───────────────────────────────────────────────────────────

_PROFILE_MARKERS = ("config.yaml", ".env", "SOUL.md", "profile.yaml", "auth.json", "state.db")


def homes(hermes_home) -> list[Path]:
    """The main Hermes home and every live profile (each bot loads plugins from its own home)."""
    hermes_home = Path(hermes_home)
    out = [hermes_home]
    pdir = hermes_home / "profiles"
    try:
        for p in sorted(pdir.iterdir()):
            if (p.is_dir() and not p.name.startswith(".") and not (pdir / ".deleted" / p.name).exists()
                    and any((p / m).exists() for m in _PROFILE_MARKERS)):
                out.append(p)
    except OSError:
        pass
    return out


def _config(home: Path) -> dict:
    try:
        import yaml
        data = yaml.safe_load((home / "config.yaml").read_text(encoding="utf-8")) or {}
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def enabled(home: Path) -> bool:
    """What Hermes's loader decides: listed in plugins.enabled and not in plugins.disabled."""
    plugins = _config(Path(home)).get("plugins") or {}
    if not isinstance(plugins, dict):
        return False
    on, off = plugins.get("enabled"), plugins.get("disabled")
    on = set(on) if isinstance(on, list) else set()
    off = set(off) if isinstance(off, list) else set()
    return PLUGIN_NAME in on and PLUGIN_NAME not in off


def installed_state(home: Path, source: Path = PLUGIN_SOURCE) -> str:
    """'current', 'stale' (an older copy) or 'missing'."""
    target = Path(home) / "plugins" / PLUGIN_NAME
    if not all((target / f).is_file() for f in PLUGIN_FILES):
        return "missing"
    try:
        same = all((target / f).read_bytes() == (source / f).read_bytes() for f in PLUGIN_FILES)
    except OSError:
        return "current"  # no source to compare with (a copied bridge without it): present is what matters
    return "current" if same else "stale"


def copy_plugin(home: Path, source: Path = PLUGIN_SOURCE) -> bool:
    """Copy the plugin into ``<home>/plugins``. True when the files changed."""
    target = Path(home) / "plugins" / PLUGIN_NAME
    if installed_state(home, source) == "current":
        return False
    target.mkdir(parents=True, exist_ok=True)
    for f in PLUGIN_FILES:
        tmp = target / (".%s.new" % f)
        shutil.copyfile(source / f, tmp)
        os.replace(tmp, target / f)
    shutil.rmtree(target / "__pycache__", ignore_errors=True)
    return True


def hermes_cli(hermes_home: Path) -> list[str] | None:
    """Hermes's own command line: HERMES_BIN (the Windows launcher sets it), `hermes` on PATH, then the launcher
    inside the Hermes checkout."""
    explicit = os.environ.get("HERMES_BIN")
    if explicit and Path(explicit).is_file():
        return [explicit]
    found = shutil.which("hermes")
    if found:
        return [found]
    for rel in (".hermes/bin/hermes", ".hermes/bin/hermes.exe"):
        p = Path(hermes_home) / "hermes-agent" / rel
        if p.is_file():
            return [str(p)]
    return None


def enable(home: Path, cli: list[str] | None, timeout: int = 300) -> tuple[bool, str]:
    """Enable through Hermes (`hermes plugins enable`), which also asks a running gateway to load it."""
    if enabled(home):
        return True, "already enabled"
    if not cli:
        return False, "the hermes command wasn't found"
    env = dict(os.environ, HERMES_HOME=str(home))
    try:
        r = subprocess.run([*cli, "plugins", "enable", PLUGIN_NAME], env=env, capture_output=True, text=True,
                           timeout=timeout, stdin=subprocess.DEVNULL)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return False, type(exc).__name__
    if enabled(home):
        return True, "enabled"
    tail = " ".join((r.stderr or r.stdout or "").split())[-200:]
    return False, "hermes plugins enable exited %s%s" % (r.returncode, ": " + tail if tail else "")


def install(hermes_home, source: Path = PLUGIN_SOURCE, out=print) -> int:
    """Copy and enable the plugin in every home. Returns how many homes still lack it (0 = all set)."""
    hermes_home = Path(hermes_home)
    cli = hermes_cli(hermes_home)
    missing = 0
    changed_any = False
    for home in homes(hermes_home):
        label = "main home" if home == hermes_home else "profile " + home.name
        before = installed_state(home, source)
        try:
            changed = copy_plugin(home, source)
        except OSError as exc:
            out("Phone note plugin: couldn't copy it into %s (%s)." % (home / "plugins", type(exc).__name__))
            missing += 1
            continue
        changed_any = changed_any or changed
        ok, how = enable(home, cli)
        if ok:
            copied = ("updated, " if before == "stale" else "copied, ") if changed else ""
            out("Phone note plugin (%s): %s%s." % (label, copied, how))
        else:
            missing += 1
            out("Phone note plugin (%s): copied but not enabled (%s). Enable it: HERMES_HOME=%s hermes plugins "
                "enable %s" % (label, how, home, PLUGIN_NAME))
    if changed_any:
        out("Hermes loads plugin changes when the gateway restarts (a first enable may load it at once).")
    return missing


def doctor_check(hermes_home, profiles=None, profile_home=None, source: Path = PLUGIN_SOURCE) -> tuple[str, str, str]:
    """(status, detail, fix) for --doctor: the plugin is present, current and enabled for every bot."""
    if profiles is not None and profile_home is not None:
        try:
            targets = [(pid, Path(profile_home(pid))) for pid in profiles()]
        except Exception:
            targets = [("default", Path(hermes_home))]
    else:
        targets = [("default" if h == Path(hermes_home) else h.name, h) for h in homes(hermes_home)]
    problems = []
    for pid, home in targets:
        state = installed_state(home, source)
        if state == "missing":
            problems.append("%s: not installed" % pid)
        elif not enabled(home):
            problems.append("%s: not enabled" % pid)
        elif state == "stale":
            problems.append("%s: an older copy" % pid)
    if not problems:
        return ("ok", "Hermes knows when a message comes from the phone (%s plugin)." % PLUGIN_NAME, "")
    fix = ("Run Windows\\Install-HermesMobile.ps1 again" if os.name == "nt" else "Run Bridge/install.sh again") + (
        ", then restart the Hermes gateway so it loads the plugin. Or by hand: hermes plugins enable %s" % PLUGIN_NAME)
    return ("warn", "Replies aren't told they're going to a phone (%s)." % "; ".join(problems), fix)


def main(argv):
    if argv[:1] == ["install"]:
        home = Path(argv[argv.index("--home") + 1]) if "--home" in argv else Path(
            os.environ.get("HERMES_HOME") or Path.home() / ".hermes")
        install(home)
        return 0  # never fails the install: the bridge works without the note
    print("usage: bridge_phone_context.py install [--home HERMES_HOME]", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
