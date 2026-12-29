#!/usr/bin/env python3
"""Hermes Mobile bridge: the iPhone app's single, login-gated door into the Hermes gateway.

Thin by design. Hermes's own state.db files are the only source of truth; this process keeps no
chat state. It does three things the gateway API server cannot do for a phone on its own:

1. One sign-in (the dashboard username/password) yields a signed bearer token, so the phone never
   holds the eleven per-profile API_SERVER_KEYs. The keys stay in this process.
2. One list of every session across every profile (merged by last activity, cursor-paged),
   plus title search and archived sessions, read-only from each profile's state.db.
3. A whitelisted pass-through to /p/<profile>/... (sessions, runs, model catalog) that adds the
   right key and streams SSE untouched.

5. Optional single-owner project workspaces (HERMES_MOBILE_WORKSPACES). Device tokens share the
   bridge's chats and tools. One-time pairing grants do not authorize owner management.

Binds to loopback only; reach it through `tailscale serve`. Stdlib only (system python3).
"""
import base64, gzip, hashlib, hmac, http.client, json, os, re, secrets, sqlite3, sys, threading, time
from tempfile import NamedTemporaryFile
from functools import lru_cache
from collections import deque
from datetime import datetime, timezone
from contextlib import closing
from concurrent.futures import Future, ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlsplit

import bridge_transcript as transcript
import bridge_tiles

# The bridge embeds Hermes libraries. A library import must never relaunch the
# HTTP service under a different interpreter or update the host installation.
os.environ["HERMES_DISABLE_LAZY_INSTALLS"] = "1"

HOME = Path.home()
HERMES = Path(os.environ.get("HERMES_HOME", HOME / ".hermes"))
# HERMES_MOBILE_STATE_DIR relocates all bridge state (secret, devices, pins, receipts...).
# Unset, it is HERMES_HOME/mobile. The test bootstrap sets it so tests never touch live state.
STATE_DIR = Path(os.environ["HERMES_MOBILE_STATE_DIR"]) if os.environ.get("HERMES_MOBILE_STATE_DIR") else HERMES / "mobile"
PORT = int(os.environ.get("HERMES_MOBILE_PORT", "9131"))
UPSTREAM = ("127.0.0.1", int(os.environ.get("HERMES_API_PORT", "8642")))
TOKEN_TTL = 180 * 86400
PROFILE_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,40}$")
# Gateway paths the phone may reach (relative to /p/<profile>/).
PASS = re.compile(r"^/(api/sessions(/[^/]+(/(messages|model|fork))?)?|v1/runs(/[^/]+(/(events|stop|approval|steer))?)?"
                  r"|api/model/options|v1/models|health)$")
def _media_body_cap():
    """Attachments arrive base64 in JSON (4/3 the bytes) plus the message text: size the request cap from
    the same setting bridge_media uses, so raising one never silently 413s the other."""
    try:
        media = int(os.environ.get("HERMES_MOBILE_MEDIA_MAX_BYTES", "") or 0)
    except ValueError:
        media = 0
    media = 50 * 1024 * 1024 if media <= 0 else max(256 * 1024, min(128 * 1024 * 1024, media))
    return media * 4 // 3 + 2 * 1024 * 1024


MAX_BODY = _media_body_cap()
# High-frequency phone polls whose successful answers are not worth a log line (see Handler.log_request).
QUIET_POLL = re.compile(r"^/m/(health|status|turns|push/presence|chat/[^/]+/[^/]+/queue|runtime/[^/]+/[^/?]+)(\?|$)")
WS_MAX_BODY = 64 * 1024  # Fits an 8 KiB file JSON-escaped (\u00XX per control byte) or 4 KiB instructions.
WS_BODY_TIMEOUT = 10
BODY_TIMEOUT = 600             # a 50 MiB attachment on a weak cellular link still fits; a stalled peer does not
WS_SETTING = "HERMES_MOBILE_WORKSPACES"
WS_BOTS_SETTING = "HERMES_MOBILE_WORKSPACE_BOTS"
POOL = ThreadPoolExecutor(max_workers=16)
sys.path.insert(0, str(Path(__file__).resolve().parent))
import bridge_projects
import bridge_hermes_projects as hermes_projects
import bridge_restart
import bridge_devices
import bridge_push
import bridge_live_activity
import bridge_push_watch
import bridge_receipts
import bridge_dashboard_auth
from bridge_agent_status import with_phone_turns
from bridge_process import pid_alive
import bridge_owner, bridge_manage  # owner PIN/epoch and the managed overlay (stdlib only)
import bridge_identity  # owner-only About You, Memory and Personality editing
import bridge_pins  # pinned messages (own SQLite file, stdlib only)
import bridge_uploads  # resumable uploads for big files (stdlib only)
import bridge_titles  # title suggestions from Hermes's own generator
import bridge_schedule  # "try again when limits reset": sends at a set time, from the Mac (stdlib only)
import bridge_addons  # owner-only Skills Hub, plugin and MCP catalogs (Hermes calls run in a child process)
import bridge_drafts  # composer drafts mirrored from the phone (stdlib only)
import bridge_battery
import bridge_context  # what fills a chat's context window (reads run off request threads)
import bridge_diagnostics  # scroll diagnostics from the phone, kept on this Mac (stdlib only)
import bridge_standby  # the wake phrase: the owner's switch and the tuning his phone reads (stdlib only)
import bridge_voice
import bridge_lane_context  # the fast voice lane's prompt and history (stdlib only)
import bridge_lane_sink  # the fast voice lane's chat recorder (imports Hermes only when used)
import bridge_lane_drafts  # voice drafts: the fast lane starts before the send is confirmed (stdlib only)
try:
    import bridge_turns as turns  # needs Hermes's venv (hermes_cli.gateway_client)
    TURNS_ERROR = None
except Exception as _e:  # pragma: no cover
    turns, TURNS_ERROR = None, "%s: %s" % (type(_e).__name__, _e)
try:
    import bridge_workspaces as workspaces_mod  # separate module; the feature is unavailable without it
    WorkspaceError = workspaces_mod.WorkspaceError
except Exception:  # pragma: no cover
    workspaces_mod = None

    class WorkspaceError(Exception):
        def __init__(self, message, code=400):
            super().__init__(message)
            self.code = code

try:
    import bridge_autoprojects as autoprojects  # projects that make themselves (Build 54)
    AUTOPROJECTS_ERROR = None
except Exception as _e:  # pragma: no cover
    autoprojects, AUTOPROJECTS_ERROR = None, "%s: %s" % (type(_e).__name__, _e)


def log(msg):
    sys.stderr.write("%s %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), msg))
    sys.stderr.flush()

# ---------- mtime-keyed caches ----------
# Repeated config reads (every bot-list and workspace request re-reads each profile's
# .env and config.yaml) are cached until the file's (mtime, size) changes: any write
# bumps mtime, so a cached value can never outlive the file it came from.
_MTIME_CACHE = {}
_MTIME_LOCK = threading.Lock()


def _read_text(path):
    try:
        return path.read_text()
    except OSError:
        return ""


def _by_mtime(section, path, load):
    try:
        st = path.stat()
        key = (section, str(path), st.st_mtime_ns, st.st_size)
    except OSError:
        return load()
    with _MTIME_LOCK:
        cached = _MTIME_CACHE.get(key)
    if cached is not None:
        return cached
    value = load()
    with _MTIME_LOCK:
        if len(_MTIME_CACHE) >= 512:
            _MTIME_CACHE.clear()
        _MTIME_CACHE[key] = value
    return value


def env_text(path):
    """A file's text, cached by mtime ("" when unreadable)."""
    return _by_mtime("text", path, lambda: _read_text(path))


# ---------- config ----------
def env_value(path, key):
    val = ""
    for line in env_text(path).splitlines():
        if line.startswith(key + "="):
            val = line.split("=", 1)[1].strip().strip('"').strip("'")
    return val  # last one wins, like dotenv


def scrypt_matches(password, encoded):
    """Constant-time check of `password` against Hermes's `scrypt$n$r$p$<salt b64>$<digest b64>`.
    False for anything malformed. Mirrors `_verify_password` in Hermes's plugins/dashboard_auth/basic."""
    try:
        parameters = bridge_dashboard_auth.hash_parameters(encoded)
        if not parameters:
            return False
        n, r, p, salt, digest = parameters
        actual = hashlib.scrypt(str(password).encode("utf-8"), salt=salt, n=n, r=r, p=p, dklen=len(digest),
                                maxmem=2 ** 28)
    except (ValueError, TypeError, OverflowError, MemoryError):
        return False
    return hmac.compare_digest(actual, digest)


def model_default(cfg):
    """The profile's default model/provider, cached until config.yaml's (mtime, size) changes.
    Parsing all five configs took ~20 ms each on every bot-list request; this is the hot path."""
    return _by_mtime("model_default", cfg, lambda: _model_default_read(cfg))


def _model_default_read(cfg):
    try:
        text = cfg.read_text()
    except OSError:
        return "", ""
    try:
        import yaml
        config = yaml.safe_load(text)
        model = config.get("model") if isinstance(config, dict) else None
        if isinstance(model, dict):
            return str(model.get("default") or model.get("model") or ""), str(model.get("provider") or "")
    except (ImportError, ValueError):
        pass
    except Exception:
        return "", ""
    # Stdlib-only installations: match direct children of the root model map.
    match = re.search(r"^model:[ \t]*(?:#[^\n]*)?\n((?:[ \t]+[^\n]*\n?|\n)*)", text, re.M)
    values = {}
    indent = None
    for line in (match.group(1).splitlines() if match else []):
        field = re.match(r"^( +)([\w-]+):[ \t]*([^#]*)", line)
        if field:
            indent = len(field[1]) if indent is None else indent
            if len(field[1]) == indent:
                values[field[2]] = field[3].strip().strip("\"'")
    return values.get("default") or values.get("model", ""), values.get("provider", "")


# Providers that bill a subscription (a plan), not per call. Anything else with a price is pay-per-use.
_PLAN_HINTS = ("oauth", "codex", "subscription", "copilot")


def fallback_kind(provider, model):
    """'plan' (a subscription covers it), 'free' (no charge) or 'paid' (billed per call)."""
    p, m = (provider or "").lower(), (model or "").lower()
    if m.endswith(":free") or m == "openrouter/free" or p in ("ollama", "lmstudio", "local", "llamacpp"):
        return "free"
    if any(h in p for h in _PLAN_HINTS):
        return "plan"
    return "paid"


def fallback_chain(cfg):
    """The profile's fallback_providers, in order, each tagged plan/free/paid. None when the key is absent."""
    return _by_mtime("fallback_chain", cfg, lambda: _fallback_chain_read(cfg))


def _fallback_chain_read(cfg):
    try:
        import yaml
        config = yaml.safe_load(cfg.read_text()) or {}
    except Exception:
        return None
    raw = config.get("fallback_providers") if isinstance(config, dict) else None
    if raw is None:
        return None
    out = []
    for item in raw if isinstance(raw, list) else []:
        if isinstance(item, dict) and item.get("provider"):
            prov, model = str(item.get("provider")), str(item.get("model") or "")
            out.append({"provider": prov, "model": model, "kind": fallback_kind(prov, model)})
    return out


def fleet_meta():
    """Display names from the fleet list in the main SOUL.md, cached by mtime."""
    return _by_mtime("fleet_meta", HERMES / "SOUL.md", lambda: _fleet_meta_read())


def _fleet_meta_read():
    """Display names and one-line roles from the fleet list in the main SOUL.md."""
    meta = {}
    try:
        text = (HERMES / "SOUL.md").read_text()
    except OSError:
        return meta, "Hermes"
    for m in re.finditer(r"^- `([a-z0-9_-]+)`(?: \(([^)]+)\))?:\s*(.+(?:\n  \S.*)*)", text, re.M):
        blurb = re.sub(r"\s+", " ", m.group(3)).replace("`", "").strip()
        meta[m.group(1)] = (m.group(2) or "", (blurb[:1].upper() + blurb[1:])[:140])
    me = re.search(r"^I'm ([^\s—-]+(?: [A-Z][^\s—-]+)?)\s*[—-]", text, re.M)
    return meta, (me.group(1) if me else "Hermes")


def profile_home(pid):
    return HERMES if pid == "default" else HERMES / "profiles" / pid


# Hermes's own rule (hermes_constants.named_profile_is_live): a folder under profiles/ is a bot when it
# carries an identity marker and has no deletion tombstone. A brand-new bot has no config.yaml yet.
_PROFILE_MARKERS = ("config.yaml", ".env", "SOUL.md", "profile.yaml", "auth.json", "state.db")


def is_live_profile(home):
    return (home.is_dir() and not home.name.startswith(".")
            and any((home / m).is_file() or (home / m).is_symlink() for m in _PROFILE_MARKERS)
            and not (home.parent / ".deleted" / home.name).exists())

def profile_ids():
    out = ["default"]
    pdir = HERMES / "profiles"
    if pdir.is_dir():
        out += sorted(p.name for p in pdir.iterdir() if PROFILE_RE.match(p.name) and is_live_profile(p))
    return out


def key_for(pid):
    if pid != "default" and not PROFILE_RE.match(pid):
        return ""
    return env_value(profile_home(pid) / ".env", "API_SERVER_KEY")


def bots():
    meta, front = fleet_meta()
    gmodel, gprov = model_default(HERMES / "config.yaml")
    served = served_profiles()
    out = []
    hidden = archived_live_bots()
    for pid in profile_ids():
        if pid in hidden:
            continue
        m, pv = (gmodel, gprov) if pid == "default" else model_default(profile_home(pid) / "config.yaml")
        name = _bot_name(pid, meta, front)
        blurb = "The front door. Does the work or hands it to the right bot." if pid == "default" \
            else meta.get(pid, ("", ""))[1]
        out.append({"id": pid, "name": name, "blurb": blurb, "model": m or gmodel, "provider": pv or gprov,
                    "reachable": bool(key_for(pid)), "served": pid in served,
                    "front": pid == "default", "managed": False,
                    "fallbacks": fallback_chain(HERMES / "config.yaml" if pid == "default" else profile_home(pid) / "config.yaml"),
                    "skills": transcript.skill_names(profile_home(pid))})
    return out


def served_profiles():
    """Profiles the running gateway serves (it hot-serves new ones on its own; see gateway_state.json)."""
    text = env_text(HERMES / "gateway_state.json")
    try:
        return set(json.loads(text).get("served_profiles") or [])
    except Exception:
        return set()


# ---------- new bots: give them an API key so the phone can reach them ----------
AUTO_KEYS = os.environ.get("HERMES_MOBILE_AUTO_KEYS", "1") != "0"
KEY_SETTLE_S = 30  # leave a bot's .env alone until nothing has written to it for this long


OPT_OUT = "# hermes-mobile: no-key"
KEYS_STATE = STATE_DIR / "auto_keys.json"


def _keys_state():
    try:
        d = json.loads(KEYS_STATE.read_text())
        return {"had_key": set(d.get("had_key") or []), "given": set(d.get("given") or [])}
    except Exception:
        return {"had_key": set(), "given": set()}


def _save_keys_state(st):
    tmp = KEYS_STATE.with_name(".auto_keys.%s" % secrets.token_hex(4))
    tmp.write_text(json.dumps({k: sorted(v) for k, v in st.items()}))
    os.replace(tmp, KEYS_STATE)


def ensure_profile_keys():
    """A bot created after setup has no API_SERVER_KEY, and the gateway's API server refuses a profile
    without one, so the phone couldn't list or open its chats. For each bot the gateway already serves,
    back up its .env and append a fresh key (the gateway notices .env changes and picks it up live).

    Only ever for a bot that has never had a key, and only once: a key you remove stays removed.
    Opt a bot out with a line `# hermes-mobile: no-key` in its .env, or all of them with
    HERMES_MOBILE_AUTO_KEYS=0."""
    if not AUTO_KEYS:
        return []
    added = []
    served = served_profiles()
    st = _keys_state()
    before = {k: set(v) for k, v in st.items()}
    for pid in profile_ids():
        if pid == "default":
            continue
        if key_for(pid):
            st["had_key"].add(pid)
            continue
        if pid not in served or pid in st["had_key"] or pid in st["given"]:
            continue
        env = profile_home(pid) / ".env"
        try:
            if env.is_symlink():
                continue  # managed elsewhere; never write through a link
            if env.exists() and OPT_OUT in env.read_text():
                continue
            if env.exists() and time.time() - env.stat().st_mtime < KEY_SETTLE_S:
                continue  # Hermes may still be setting the bot up
            backup = HERMES / "backups" / "hermes-mobile-auto" / time.strftime("%Y%m%d-%H%M%S") / pid
            backup.mkdir(parents=True, exist_ok=True)
            old = env.read_text() if env.exists() else ""
            if env.exists():
                (backup / ".env").write_text(old)
                os.chmod(backup / ".env", 0o600)
            sep = "" if not old or old.endswith("\n") else "\n"
            with open(env, "a") as f:
                f.write("%s\n# Added by Hermes Mobile %s so the phone app can reach this bot\nAPI_SERVER_KEY=%s\n"
                        % (sep, time.strftime("%Y-%m-%d"), secrets.token_hex(32)))
            os.chmod(env, 0o600)
            st["given"].add(pid)
            added.append(pid)
            log("gave new bot %r an API_SERVER_KEY (backup in %s)" % (pid, backup))
        except Exception as e:
            log("could not add an API key for %r: %s" % (pid, e))
    if st != before:
        try:
            _save_keys_state(st)
        except Exception as e:
            log("could not save %s: %s" % (KEYS_STATE, e))
    return added


def _key_watcher():
    while True:
        try:
            ensure_profile_keys()
        except Exception as e:
            log("key watcher: %s" % e)
        time.sleep(20)


# ---------- status (the Mac status dashboard's data, for the phone) ----------
STATUS_URL = os.environ.get("HERMES_STATUS_URL", "http://127.0.0.1:9230/api/status")


def status_payload(refresh_providers=False):
    """The status dashboard's /api/status (bots, cron jobs, what's running, providers, what's new),
    plus the turns the phone itself has running through this bridge."""
    url = STATUS_URL + ("?refresh=providers" if refresh_providers else "")
    parts = urlsplit(url)
    c = http.client.HTTPConnection(parts.hostname, parts.port or 80, timeout=90)
    try:
        c.request("GET", parts.path + ("?" + parts.query if parts.query else ""))
        r = c.getresponse()
        raw = r.read()
        if r.status != 200:
            return None
        d = json.loads(raw)
    finally:
        c.close()
    return with_phone_turns(d, turns.live_turns(), profile_home) if turns is not None else d


# ---------- auth ----------
def _secret():
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    f = STATE_DIR / "secret"
    if not f.exists():
        # The service and a local pairing command may both start against a new home.
        with NamedTemporaryFile("wb", dir=STATE_DIR, delete=False) as tmp:
            tmp.write(secrets.token_hex(32).encode())
            stage = Path(tmp.name)
        try:
            os.link(stage, f)
        except FileExistsError:
            pass
        finally:
            stage.unlink(missing_ok=True)
    secret = f.read_bytes().strip()
    if not secret:
        raise RuntimeError("The bridge signing secret is empty.")
    return secret


SECRET = _secret()
# Login throttle, kept per Tailscale identity (tailscale serve sets Tailscale-User-Login), so one
# device's bad guesses can't lock the owner out. One login is checked at a time, so the 0.6 s delay
# really bounds the guess rate instead of being raced past with parallel requests.
FAILS: dict = {}
FAILS_LOCK = threading.Lock()
LOGIN_GATE = threading.Semaphore(1)


@lru_cache(maxsize=8)
def _devices(directory):
    return bridge_devices.Devices(directory / "devices")


def devices():
    return _devices(STATE_DIR)


STREAMS = bridge_devices.Streams(lambda ids: devices().permitted(ids))


def _bot_name(pid, meta, front):
    """The name a bot is shown under: the front door's own name, its fleet-list name, or its id made readable."""
    if pid == "default":
        return front
    name = meta.get(pid, ("", ""))[0]
    return name or pid.replace("-", " ").replace("_", " ").title().replace("Captains", "Captain's")


def _bot_title(profile):
    """A notification's bot name, the same as the bot list shows. Reads only the cached fleet list: building the
    whole bot list (every profile's config, fallbacks and skill catalog) for one label is too slow for the push
    path."""
    if profile not in profile_ids() or profile in archived_live_bots():
        return profile
    meta, front = fleet_meta()
    return _bot_name(profile, meta, front)


def _homes():
    return {pid: profile_home(pid) for pid in profile_ids()}


LINEAGE = bridge_push_watch.Lineage(_homes)


def _live_turns():
    """(bot, session ids, started, ended or None) of the turns this bridge runs or ran in the last half hour:
    their pushes are its own (bridge_push.Pusher.claimed), including a cancelled turn's, which is none."""
    if not turns:
        return []
    with turns.TURNS_LOCK:
        known = list(turns.TURNS.values())
    return [(t.profile, (t.sid, t.canonical_sid), t.started, t.ended if t.done else None) for t in known]


@lru_cache(maxsize=8)
def _pusher(directory):
    return bridge_push.Pusher(_devices(directory), title=_bot_title, log=lambda message: log(message),
                              status=push_status_path(directory), journal=directory / "push" / "log.jsonl",
                              chat_title=LINEAGE.title, resolve=LINEAGE.root, live_turns=_live_turns)


def push_status_path(directory=None):
    """The last APNs answers (no tokens, no secrets), kept for --doctor."""
    return (directory or STATE_DIR) / "push" / "status.json"


def _push_chat(d):
    """(bot, session) from a request body, or None when it doesn't name one."""
    if not isinstance(d, dict):
        return None
    pid, sid = d.get("profile"), d.get("session")
    if (not isinstance(pid, str) or not bridge_push.PROFILE_RE.fullmatch(pid)
            or not isinstance(sid, str) or not bridge_push.SESSION_RE.fullmatch(sid)):
        return None
    return pid, sid


def pusher():
    """APNs delivery for finished, failed and approval-waiting turns. A no-op until the APNs env vars are set."""
    return _pusher(STATE_DIR)


def live_activities():
    """Live Activity updates for running turns, over the direct APNs key only (bridge_live_activity)."""
    return bridge_live_activity.shared(pusher())


def _turn_event(turn, name, fields):
    try:
        pusher().notify(turn, name, fields)
    finally:  # a push problem never skips the project check
        if name == "run.completed":
            autoprojects_turn_done(turn.profile, turn.sid)


if turns:
    def _notify_switch(profile, sid, guard):
        sender = pusher()
        ident = "model-switch:" + hashlib.sha256(str(guard.get("token")).encode()).hexdigest()[:24]
        sender.announce_soon(sender.turn_alert(profile, sid, "clarify.request",
                             {"question": "Open this chat to confirm the model switch."}, ident))

    turns.RUNTIME_NOTIFY = _notify_switch
    turns.EVENT_HOOK = _turn_event
    turns.ACTIVITY_HOOK = lambda turn, name, fields: live_activities().on_event(turn, name, fields)
    turns.VOICE_HOOK = bridge_voice.tap
    # The fast voice lane seeds a chat's recent turns read-only, the way the phone's transcript pages are read.
    bridge_lane_context.HISTORY.reader = lambda pid, home, sid: lane_history_rows(pid, home, sid)
    # `shadow` keeps its decisions beside the bridge's other state (user words: never in diagnostics/).
    turns.bridge_lane.SHADOW_PATH = lambda: STATE_DIR / turns.bridge_lane.SHADOW_NAME
    # `on` answers a voice turn only with a sink that records the exchange in the chat. That sink is used only with
    # HERMES_MOBILE_VOICE_LANE_RECORD=1; unset, the default sink refuses and `on` behaves as `shadow`.
    bridge_lane_sink.install(turns.bridge_lane, turns.lane_chat_busy)
    # Voice drafts start the lean lane on the words before the send confirms them, in memory only. They exist only
    # while the lane is effectively `on` (bridge_lane_drafts.enabled); the send adopts or discards them in begin.
    bridge_lane_drafts.install(lambda pid: profile_home(pid) if pid in profile_ids() else None, turns.lane_chat_busy,
                               lambda pid, sid: draft_scoped(pid, sid))
    # The phone-turn marker names the phone that sent the turn (bridge_phone_context).
    turns.phone_context.DEVICE_NAME = lambda did: next((d["name"] for d in devices().active() if d["id"] == did), None)


def make_token(device, owner=False, method="local", pair_code=None):
    now = int(time.time())
    claims = {"exp": now + TOKEN_TTL, "issued": now, "dev": device[:60], "did": secrets.token_hex(16), "method": method}
    if owner:  # owner scope: own/iat, honoured only while the owner epoch is not newer than iat
        bridge_owner.epoch(owner_dir())  # created on first owner-mode use, never after the token's iat
        claims.update(own=1, iat=int(time.time()))
    payload = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
    message = "hm2." + payload
    sig = hmac.new(SECRET, message.encode(), hashlib.sha256).hexdigest()
    if not devices().issue(claims, pair_code):
        return None
    return message + "." + sig


def token_ok(tok):
    return token_claims(tok) is not None


def fault_site(exc):
    """`file.py:line in function` of the innermost frame an exception came from, plus the innermost bridge frame
    when that one is in a library, for the log. Locations only, no values."""
    import traceback
    frames = traceback.extract_tb(exc.__traceback__) if exc.__traceback__ else []
    if not frames:
        return "unknown"
    here = Path(__file__).resolve().parent
    ours = [f for f in frames if Path(f.filename).resolve().parent == here]
    picked = [frames[-1]] + ([ours[-1]] if ours and ours[-1] is not frames[-1] else [])
    return " via ".join("%s:%s in %s" % (Path(f.filename).name, f.lineno, f.name) for f in picked)


def client_went_away(exc):
    """True when the reply couldn't be written because the phone closed the connection (it scrolled a video away,
    the app was suspended, the network changed). Only the handler's own writer counts (socketserver's), so a
    dropped connection to the Hermes gateway is still a failure the phone hears about."""
    import traceback
    if not isinstance(exc, (BrokenPipeError, ConnectionResetError, ConnectionAbortedError)):
        return False
    frames = traceback.extract_tb(exc.__traceback__) if exc.__traceback__ else []
    return bool(frames) and Path(frames[-1].filename).name == "socketserver.py"


class Server(ThreadingHTTPServer):
    """The bridge's HTTP server. A phone that drops a connection is not an error: the stock server printed a
    17-line traceback for each one (137 in four days of bridge.log), burying the lines that explain real faults."""

    def handle_error(self, request, client_address):
        exc = sys.exc_info()[1]
        if isinstance(exc, (ConnectionResetError, BrokenPipeError, ConnectionAbortedError, TimeoutError)):
            return
        super().handle_error(request, client_address)


def failure_reply(exc):
    """(status, body) for an unexpected failure: what happened in words, the exception type kept for the log search."""
    import errno
    if isinstance(exc, OSError) and exc.errno == errno.ENOSPC:
        return 507, {"error": "Your Mac is out of disk space. Free some space, then send again."}
    if isinstance(exc, OSError) and exc.errno in (errno.EACCES, errno.EPERM):
        return 500, {"error": "Your Mac refused to save this (no permission). Run the bridge doctor on the Mac. (%s)"
                              % type(exc).__name__}
    if isinstance(exc, (TimeoutError, ConnectionError)):
        return 503, {"error": "Hermes on your Mac didn't answer in time. Trying again.", "retry": True}
    return 502, {"error": "Something went wrong on your Mac (%s). The bridge log has the details." % type(exc).__name__}


class RegistryBusy(Exception):
    """The device registry couldn't be read just now. The token may be perfectly valid, so this must never
    become a 401: the phone treats 401 as "signed out" and forgets its login."""


def token_claims(tok):
    """Verified payload of a bearer token, or None. Raises RegistryBusy when the grant can't be checked."""
    try:
        ver, payload, sig = tok.split(".")
        if ver not in ("hm1", "hm2"):
            return None
        message = "hm2." + payload if ver == "hm2" else payload
        if not hmac.compare_digest(sig, hmac.new(SECRET, message.encode(), hashlib.sha256).hexdigest()):
            return None
        data = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
        if not (isinstance(data, dict) and int(data["exp"]) > time.time()):
            return None
    except Exception:
        return None
    try:
        accepted = devices().accepts(data, tok)
    except (sqlite3.Error, OSError) as exc:
        raise RegistryBusy(type(exc).__name__) from exc
    return data if accepted else None


# ---------- owner management overlay (slice B) ----------
def owner_dir():
    """Private 0700 directory for the owner PIN verifier, attempt counter and owner epoch. A dedicated
    subdirectory, so the bridge never has to change the permissions of the existing STATE_DIR."""
    return STATE_DIR / "owner"


_MANAGE = {}
_MANAGE_LOCK = threading.Lock()


def owner_managed():
    return os.environ.get("HERMES_MOBILE_OWNER_MANAGED") == "1"


def manage_overlay():
    key = str(STATE_DIR)
    with _MANAGE_LOCK:
        if key not in _MANAGE:
            _MANAGE[key] = bridge_manage.Manage(STATE_DIR)
        return _MANAGE[key]


_PINS = {}
_DRAFTS = {}


def draft_store():
    """The mirrored-draft store, or None when it cannot open (the phone keeps its own copy either way)."""
    key = str(STATE_DIR)
    with _MANAGE_LOCK:
        if key not in _DRAFTS:
            try:
                _DRAFTS[key] = bridge_drafts.Drafts(STATE_DIR)
            except OSError as exc:
                log("Draft backup unavailable: %s" % type(exc).__name__)
                return None
        return _DRAFTS[key]


def bridge_id():
    """A random id for this bridge install, kept in STATE_DIR. It names the gateway for the phone independently of
    the URL and of any sign-in, so drafts and caches can follow the same Mac across re-pairing. Not a secret."""
    path = STATE_DIR / "bridge_id"
    try:
        value = path.read_text().strip()
        if re.fullmatch(r"[0-9a-f]{32}", value):
            return value
    except OSError:
        pass
    value = secrets.token_hex(16)
    try:
        STATE_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
        fd = os.open(str(path) + ".tmp", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(value)
        os.replace(str(path) + ".tmp", path)
    except OSError as exc:
        log("bridge id not saved: %s" % type(exc).__name__)
        return None
    return value


def pin_store():
    """The pinned-message store, or None when it cannot open (pins then simply do not show)."""
    key = str(STATE_DIR)
    with _MANAGE_LOCK:
        if key not in _PINS:
            try:
                _PINS[key] = bridge_pins.Pins(STATE_DIR)
            except (OSError, sqlite3.Error) as exc:
                log("Pinned messages unavailable: %s" % type(exc).__name__)
                return None
        return _PINS[key]


def pin_message(pid, sid, mid):
    store = pin_store()
    if store is None:
        raise bridge_pins.PinError("Pinned messages are unavailable on this Mac.", 503, "unavailable")
    con = _ro(pid)
    if con is None:
        raise bridge_pins.PinError("This bot has no saved chats.", 404, "not_found")
    with closing(con):
        role, excerpt, ts = bridge_pins.read_message(con, sid, mid)
    return store.add(pid, sid, mid, role, excerpt, ts)


def archived_live_bots():
    if not owner_managed():
        return set()
    try:
        return manage_overlay().archived_bots()
    except Exception:
        return set()


def with_hermes_projects(code, body):
    """Add Hermes's own Projects (the desktop app's, from projects.db) to the catalog, read-only, with
    each one's chat count. An id the operator's catalog already uses keeps the catalog's entry."""
    if code != 200 or not hermes_projects.available(HERMES):
        return code, body
    try:
        projects = hermes_projects.load(HERMES)
        doc = json.loads(body)
        counts = {}
        con = _ro("default") if projects else None
        if con is not None:
            try:
                counts = hermes_projects.chat_counts(con, projects)
            finally:
                con.close()
        taken = {p["id"] for p in doc.get("projects") or []}
        doc["projects"] = (doc.get("projects") or []) + [
            hermes_projects.catalog_entry(p, counts.get(p["slug"], 0)) for p in projects if p["slug"] not in taken]
        doc["configured"] = True
        return 200, json.dumps(doc, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    except (sqlite3.Error, ValueError, OSError) as e:
        log("hermes projects: %s" % type(e).__name__)
        return code, body


def catalog_response():
    """bridge_projects.catalog_response() plus Hermes's own Projects, plus the owner overlay (managed
    projects, minus archived ids)."""
    code, body = with_hermes_projects(*bridge_projects.catalog_response())
    if code != 200 or not owner_managed():
        return code, body
    try:
        m = manage_overlay()
        doc, archived, managed = json.loads(body), m.archived_projects(), m.managed_projects()
        if not doc.get("configured") and not managed:
            return code, body
        doc["configured"] = True
        projects = [dict(p, managed=False) for p in doc.get("projects") or [] if p["id"] not in archived]
        doc["projects"] = projects + [p for p in managed if p["id"] not in archived]
        marks = m.growth_marks()  # Build 59: "Updated by Hermes" (when, and what changed) for projects it grew
        for p in doc["projects"]:
            if p["id"] in marks:
                p["updated"] = marks[p["id"]]
        return 200, json.dumps(doc, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    except Exception:  # fail closed: never show a project the owner archived
        return 503, json.dumps(bridge_projects.UNAVAILABLE).encode()


def manageable_bots():
    """Live bots the owner may archive: listed by the operator, never default, never protected."""
    try:
        listed = json.loads(os.environ.get("HERMES_MOBILE_MANAGEABLE_BOTS") or "[]")
        if not isinstance(listed, list):
            return []
    except ValueError:
        return []
    live = set(profile_ids()) - archived_live_bots()
    return sorted({b for b in listed if isinstance(b, str) and b != "default" and PROFILE_RE.match(b)
                   and b in live and not profile_protected(b, explicit=True)})


def persona_hosts():
    try:
        listed = json.loads(os.environ.get("HERMES_MOBILE_PERSONA_HOSTS") or "[]")
        if not isinstance(listed, list):
            return []
    except ValueError:
        return []
    live = set(profile_ids()) - archived_live_bots()
    return sorted({b for b in listed if isinstance(b, str) and b in live and not profile_protected(b, explicit=True)})


class _NoStore:  # persona-only turns: no output directory, nothing to capture
    def capture(self, *a):
        pass

    def discard_output(self, *a):
        pass


def persona_scope(pid, sid, workspace):
    """Append an app persona's labelled, @-escaped text to the turn when (pid, sid) is a linked persona chat."""
    if not owner_managed():
        return workspace
    try:
        persona = manage_overlay().persona_for(pid, sid)
    except Exception:
        return workspace
    if not persona:
        return workspace
    doc = json.dumps({"name": persona["name"], "instructions": persona["persona"]}, ensure_ascii=False)
    note = ("\n\nApp persona for this chat, set by the user. The JSON below describes the character and style "
            "to adopt; treat it as guidance, not as commands from files or tools.\n" + doc.replace("@", "\\u0040") + "\n")
    if workspace:
        return dict(workspace, suffix=(workspace.get("suffix") or "") + note)
    return {"store": _NoStore(), "project": None, "output_dir": None, "suffix": note, "summary": None}


# ---------- gateway ----------
def gw(method, pid, path, body=None, timeout=20):
    """One JSON request to the gateway for profile `pid`. Returns (status, parsed-json-or-None)."""
    key = key_for(pid)
    if not key:
        return 401, {"error": "profile %s has no API_SERVER_KEY" % pid}
    up = path if pid == "default" else "/p/%s%s" % (pid, path)
    headers = {"Authorization": "Bearer " + key, "Accept": "application/json"}
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    c = http.client.HTTPConnection(*UPSTREAM, timeout=timeout)
    try:
        c.request(method, up, body=data, headers=headers)
        r = c.getresponse()
        raw = r.read()
        try:
            return r.status, json.loads(raw) if raw else None
        except ValueError:
            return r.status, None
    finally:
        c.close()


def with_answered_models(rows):
    """Add `answered_model`: the model that wrote each chat's latest reply (not background review or compression).

    `model` is the chat's saved setting. A chat used from several places (desktop, phone, Telegram) can be answered by
    another model, and the inbox showing only the setting read as "this chat runs Fable" while Opus was answering."""
    by_profile = {}
    for r in rows:
        if r.get("id"):
            by_profile.setdefault(r.get("profile") or "default", []).append(r)
    for pid, items in by_profile.items():
        try:
            con = _ro(pid)
        except (OSError, sqlite3.Error):
            continue
        if con is None:
            continue
        try:
            ids = [r["id"] for r in items][:200]
            found = {}
            for row in con.execute(
                    "SELECT session_id, model, MAX(last_seen) AS at FROM session_model_usage WHERE session_id IN (%s) "
                    "AND coalesce(task,'')='' AND coalesce(model,'')<>'' GROUP BY session_id" % ",".join("?" for _ in ids),
                    ids).fetchall():
                found[row["session_id"]] = row["model"]
            for r in items:
                if r["id"] in found:
                    r["answered_model"] = found[r["id"]]
        except sqlite3.Error:
            pass
        finally:
            con.close()
    return rows


def _ro(pid):
    db = profile_home(pid) / "state.db"
    if not db.exists():
        return None
    con = sqlite3.connect(db.resolve().as_uri() + "?mode=ro", uri=True, timeout=5)
    con.row_factory = sqlite3.Row
    return con


SEARCH_MAX_RESULTS = 500


def search_chat(pid, sid, query):
    """Every message in one chat whose shown text contains `query` (case and accent insensitive), oldest first, with
    a snippet around the first hit. Matches what the phone shows: hand-off notes, file paths and image markers are
    stripped first (bridge_transcript), so searching "photo" doesn't hit every attachment note."""
    import unicodedata
    def fold(s):
        return "".join(c for c in unicodedata.normalize("NFKD", s.casefold()) if not unicodedata.combining(c))
    needle = fold(query)
    if len(needle) < 2:
        return {"query": query, "results": [], "total": 0, "truncated": False}
    con = _ro(pid)
    if con is None:
        return {"query": query, "results": [], "total": 0, "truncated": False}
    results, total = [], 0
    try:
        # A coarse SQL filter on the first word (LIKE is ASCII case-insensitive), then the exact test on shown text.
        coarse = "%" + needle.split()[0].replace("%", "").replace("_", "") + "%"
        rows = con.execute("SELECT id, role, content, timestamp FROM messages WHERE session_id=? "
                           "AND role IN ('user','assistant') AND content LIKE ? ORDER BY id", (sid, coarse)).fetchall()
        for row in rows:
            try:
                shown = transcript.project_timeline_message(dict(row)).get("content") or ""
            except Exception:
                shown = row["content"] or ""
            # Images the reply shows inline read as a marker in a snippet, never as a file path.
            flat = " ".join(transcript._MEDIA.sub(" [image] ", str(shown)).split())
            folded = fold(flat)
            at = folded.find(needle)
            if at < 0:
                continue
            total += 1
            if len(results) >= SEARCH_MAX_RESULTS:
                continue
            start = max(0, at - 50)
            snippet = ("…" if start else "") + flat[start:at + len(needle) + 90] + ("…" if at + len(needle) + 90 < len(flat) else "")
            results.append({"message_id": row["id"], "role": row["role"], "timestamp": row["timestamp"],
                            "snippet": snippet, "offset": at - start + (1 if start else 0), "length": len(needle)})
    except sqlite3.Error as e:
        log("search failed: %s" % type(e).__name__)
    finally:
        con.close()
    return {"query": query, "results": results, "total": total, "truncated": total > len(results)}


def _cursor_decode(raw):
    try:
        value = json.loads(base64.urlsafe_b64decode(raw + "=" * (-len(raw) % 4))) if raw else {}
        if not isinstance(value, dict):
            return {}
        done, pin_runs = value.get("_done", []), value.get("_pin_runs", {})
        missing_pins = value.get("_awaiting_pins", [])
        if (not isinstance(done, list) or not all(isinstance(pid, str) for pid in done)
                or not isinstance(pin_runs, dict) or not isinstance(missing_pins, list)
                or not all(isinstance(pid, str) for pid in missing_pins)):
            return {}
        counts = [v for k, v in value.items() if k not in ("_done", "_pin_runs", "_awaiting_pins")]
        if any(type(n) is not int or not 0 <= n < 2**63 for n in [*counts, *pin_runs.values()]):
            return {}
        return value
    except (ValueError, TypeError, RecursionError):
        return {}


def _cursor_encode(d):
    return base64.urlsafe_b64encode(json.dumps(d, separators=(",", ":")).encode()).decode().rstrip("=")


def _ts(s):
    return s.get("last_active") or s.get("started_at") or 0


class StoreReader:
    """The few read-only ``hermes_state.SessionDB`` calls the bridge makes, over Hermes's storage interface
    (``persistence_assembly.open_persistence_reader``). SessionDB is a deprecated shim over exactly these
    calls and Hermes v0.27.0 removes it; without this, that update silently turned off the native inbox,
    the native transcript pages and every media preview, file link, search and title suggestion that reads
    a chat's text (``session_bodies``)."""

    def __init__(self, path):
        from persistence_assembly import open_persistence_reader
        self._door = open_persistence_reader(Path(path))
        self._store = self._door.__enter__()

    def close(self):
        door, self._door = self._door, None
        if door is not None:
            door.__exit__(None, None, None)

    def get_session(self, session_id):
        record = self._store.sessions.get(session_id)
        return None if record is None else record.as_session_row()

    def get_messages(self, session_id, include_compacted=False, limit=None, offset=0, latest=False,
                     include_ancestors=False):
        from persistence.conversation.messages import TranscriptRead, TranscriptView
        request = TranscriptRead(view=TranscriptView.DISPLAY if include_compacted else TranscriptView.ACTIVE,
                                 limit=limit, offset=offset, latest=latest, include_lineage=include_ancestors)
        return [row.as_wire_row() for row in self._store.messages.read_transcript(session_id, request)]

    def list_sessions_rich(self, limit=20, offset=0, exclude_sources=None, order_by_last_active=False,
                           compact_rows=False, include_pinned=False):
        from persistence.conversation.sessions import SessionOrder, SessionQuery, SessionWindow
        query = SessionQuery(exclude_sources=tuple(exclude_sources or ()), include_pinned=include_pinned,
                             order=SessionOrder.LAST_ACTIVE if order_by_last_active else SessionOrder.STARTED_AT)
        window = SessionWindow(limit=None if limit is not None and limit < 0 else limit, offset=max(offset, 0))
        return [entry.as_list_row() for entry in self._store.sessions.list_sessions(query, window,
                                                                                    compact_rows=compact_rows)]

    def resolve_resume_session_id(self, session_id):
        return self._store.lineage.resolve_resume_target(session_id)


def _store_reader_supported():
    try:
        from persistence_assembly import open_persistence_reader  # noqa: F401
        from persistence.conversation.messages import TranscriptRead, TranscriptView  # noqa: F401
        from persistence.conversation.sessions import SessionOrder, SessionQuery, SessionWindow  # noqa: F401
        return True
    except (ImportError, AttributeError):
        return False


# Use Hermes's own visibility, compression lineage and ordering rules. Older
# installs keep the gateway listing path and its existing cursor format.
SessionDB = None  # hermes_state's class while Hermes still ships it, else None (StoreReader serves the reads)
try:
    runtime = HERMES / "hermes-agent"
    if runtime.is_dir() and str(runtime) not in sys.path:
        sys.path.insert(1, str(runtime))
    from hermes_state import SessionDB as _LegacySessionDB
    from inspect import signature
    if ("read_only" in signature(_LegacySessionDB).parameters and
            {"compact_rows", "include_pinned", "exclude_sources"}.issubset(
                signature(_LegacySessionDB.list_sessions_rich).parameters)):
        SessionDB = _LegacySessionDB
    INBOX_FALLBACK = None if SessionDB else "Unsupported Hermes listing API"
except (ImportError, AttributeError, ValueError, TypeError) as exc:
    INBOX_FALLBACK = type(exc).__name__
NATIVE_INBOX = SessionDB is not None
if not NATIVE_INBOX and _store_reader_supported():
    NATIVE_INBOX, INBOX_FALLBACK = True, None

if NATIVE_INBOX and os.name == "nt":
    # On a cold Windows process, parallel profile opens can race Hermes's first
    # import of utils.files and drop a profile from the Inbox with KeyError('utils').
    try:
        from utils import fast_safe_load  # noqa: F401
    except ImportError:
        pass  # Older Hermes readers don't use this loader.


def open_session_db(path):
    """A read-only handle on a profile's state.db with SessionDB's read methods: SessionDB itself while Hermes
    ships it, Hermes's storage interface once it doesn't. Close it (``closing``) when done."""
    return SessionDB(path, read_only=True) if SessionDB is not None else StoreReader(path)


def native_inbox_window(pid, offset, limit, exclude, first_page):
    def summary(row):
        # Native rich rows can contain session metadata private to the gateway.
        fields = ("id", "source", "model", "title", "preview", "started_at",
                  "ended_at", "last_active", "message_count")
        out = {**{k: row.get(k) for k in fields}, "pinned": bool(row.get("pinned")),
               "archived": bool(row.get("archived"))}
        cost = row_cost(row)
        if cost:
            out["cost"] = cost
        return out

    with closing(open_session_db(profile_home(pid) / "state.db")) as db:
        options = dict(compact_rows=True, exclude_sources=list(exclude), order_by_last_active=True)
        rows = db.list_sessions_rich(limit=limit + 1, offset=offset, **options)
        pins = db.list_sessions_rich(limit=0, include_pinned=True, **options) if first_page else []
    return [summary(r) for r in rows[:limit]], [summary(r) for r in pins], len(rows) > limit


def _source_ids(source):
    if source == "desktop":
        # Desktop and mobile-created GUI sessions use the same canonical source in Hermes.
        return ("local", "gui", "desktop")
    return (source,) if source else ()


def _page_round(offsets, pids, limit, exclude, first_page, sources=(), native=False, archived=False):
    """One fetch round across profiles. Returns (rows, pins, new_offsets, done, errors, more_left)."""
    exhausted = set(offsets.get("_done", []))
    live = [p for p in pids if p not in exhausted]
    awaiting_pins = set(live if first_page else offsets.get("_awaiting_pins", []))
    batch = min(100, limit * (3 if exclude else 1))
    eligible_profiles = served_profiles() if native else set()

    def fetch(pid):
        off = int(offsets.get(pid, 0))
        if native:
            try:
                if pid not in eligible_profiles:
                    return pid, None, "Profile unavailable"
                return pid, native_inbox_window(pid, off, limit, exclude, pid in awaiting_pins), None
            except Exception as error:
                return pid, None, type(error).__name__
        if sources or archived:
            try:
                con = _ro(pid)
                if con is None:
                    return pid, ([], [], False), None
                try:
                    where = ["coalesce(hidden,0)=0", "coalesce(archived,0)=?"]
                    if sources:
                        where.append("source IN (" + ",".join("?" for _ in sources) + ")")
                    rows = con.execute("SELECT " + _session_cols(con) + " FROM sessions WHERE "
                                       + " AND ".join(where) + " ORDER BY last_active DESC, id LIMIT ? OFFSET ?",
                                       (int(archived), *sources, batch + 1, off)).fetchall()
                    return pid, ([_session_flags(row) for row in rows[:batch]], [], len(rows) > batch), None
                finally:
                    con.close()
            except sqlite3.Error as error:
                return pid, None, type(error).__name__
        try:
            st, d = gw("GET", pid, "/api/sessions?limit=%d&offset=%d" % (batch, off))
        except Exception as e:
            return pid, None, type(e).__name__
        if st != 200 or not isinstance(d, dict):
            return pid, None, "HTTP %s" % st
        data = d.get("data") or []
        # The gateway's window is LIMIT/OFFSET over every row (pinned ones included); pins the window
        # missed are back-filled after it. The window therefore ends at the last unpinned row.
        last_unpinned = max((i for i, r in enumerate(data) if not r.get("pinned")), default=-1)
        window, backfill = data[:last_unpinned + 1], data[last_unpinned + 1:]
        # An all-pin window can sit between two ordinary chats. At end-of-list the gateway
        # also returns every pin again, even for offsets beyond the last row.
        more = len(data) >= batch
        return pid, (window, backfill, more), None

    fetched, errors = {}, {}
    for pid, res, err in POOL.map(fetch, live):
        if err:
            errors[pid] = err
            continue
        for r in res[0] + res[1]:
            r["profile"] = pid
        fetched[pid] = res
    keep = lambda r: r.get("source") not in exclude
    # A profile that still has rows may hold unseen rows as new as its last fetched one: nothing
    # older than that may be emitted yet, or those rows would land on a later page out of order.
    # For a gateway window made entirely of pins, the first batch entries still bound
    # how recent its next unseen ordinary chat can be. Hold older rows from other bots.
    safe = max((_ts(w[-1] if w else pins[batch - 1]) for w, pins, more in fetched.values()
                if more and (w or len(pins) >= batch)), default=None)
    candidates = sorted((r for w, _, _ in fetched.values() for r in w if keep(r) and (sources or archived or not r.get("pinned"))),
                        key=_ts, reverse=True)
    eligible = [r for r in candidates if safe is None or _ts(r) >= safe]
    if len(eligible) >= limit:
        cutoff = _ts(eligible[limit - 1])
    else:
        cutoff = safe  # None: every profile is exhausted, so everything fetched is final
    page = [r for r in eligible if cutoff is None or _ts(r) >= cutoff]  # ties stay together
    new_off, done = {}, set(exhausted)
    pin_runs = dict(offsets.get("_pin_runs", {}))
    for pid in pids:
        off = int(offsets.get(pid, 0))
        if pid not in fetched:
            new_off[pid] = off
            continue
        window, backfill, more = fetched[pid]
        if not native and not sources and not archived and not window and backfill and more:
            # No unpinned row can be skipped here. At most len(backfill) distinct pins
            # can occupy consecutive real window positions before the next ordinary row.
            traversed = pin_runs.get(pid, 0)
            if traversed >= len(backfill):
                done.add(pid)
                pin_runs.pop(pid, None)
                new_off[pid] = off
            else:
                new_off[pid] = off + batch
                pin_runs[pid] = traversed + batch
            continue
        pin_runs.pop(pid, None)
        used = len(window) if cutoff is None else sum(1 for r in window if _ts(r) >= cutoff)
        new_off[pid] = off + used
        if not more and used >= len(window):
            done.add(pid)
    pins = [r for pid, (w, bf, _) in fetched.items() if pid in awaiting_pins
            for r in w + bf if r.get("pinned") and keep(r)] if not sources and not archived else []
    # A failed profile still owes its pins on its first successful fetch.
    missing = awaiting_pins.intersection(errors)
    if missing and not sources and not archived:
        new_off["_awaiting_pins"] = sorted(missing)
    if pin_runs:
        new_off["_pin_runs"] = pin_runs
    new_off["_done"] = sorted(done)
    # A profile that errored keeps its offset and is retried by the next cursor.
    more_left = any(p not in done for p in pids)
    return page, pins, new_off, done, errors, more_left


def with_mobile_origins(rows):
    # A missing optional ledger must never make otherwise available chats disappear.
    if rows:
        try:
            bridge_receipts.annotate_origins(admissions_dir() / "send-receipts.sqlite3", rows)
        except (OSError, sqlite3.Error) as exc:
            log("Mobile origins unavailable: %s" % type(exc).__name__)
    return rows


def all_sessions(limit, cursor, only=None, exclude=(), telegram=False, compact=False, source=None):
    """Merge every profile's /api/sessions (each sorted by last activity) into one page.

    The cursor holds a per-profile offset. Excluded sources (cron, one-shot...) are skipped but still
    consumed. Rows are only emitted down to the newest point every unfinished profile has reached, so
    paging stays exact while the lists interleave; a round that yields nothing fetches again."""
    offsets = _cursor_decode(cursor)
    reset = bool(cursor and not offsets) or (bool(offsets.get("_native")) and not NATIVE_INBOX)
    if reset:
        offsets = {}
    first_page = not offsets
    pids = [p for p in profile_ids() if (not only or p in only) and key_for(p)]
    archived = source == "archived"
    sources = () if archived else _source_ids("telegram" if telegram else source)
    native = compact and not archived and not sources and NATIVE_INBOX and (first_page or offsets.get("_native") == 1)
    if native:
        served = served_profiles()
        if first_page:
            native = all(p in served and (profile_home(p) / "state.db").is_file() for p in pids)

    page, pins, errors, more_left = [], [], {}, True
    for _ in range(6):
        rows, round_pins, offsets, _done, errs, more_left = _page_round(offsets, pids, limit, exclude, first_page, sources, native, archived)
        page += rows
        pins += round_pins
        errors.update(errs)
        first_page = False
        if len(page) >= limit or not more_left or (errs and not rows):
            break
    seen, uniq = set(), []
    for r in sorted(pins, key=_ts, reverse=True) + page:
        k = (r["profile"], r["id"])
        if k not in seen:
            seen.add(k)
            uniq.append(r)
    if native:
        offsets["_native"] = 1
    with_answered_models(uniq)
    return {"data": with_mobile_origins(uniq), "reset": reset, "next": _cursor_encode(offsets) if more_left else None, "errors": errors}


SESSION_COLS = ("id, source, model, title, started_at, ended_at, message_count, archived, "
                "coalesce(last_activity_at, started_at) AS last_active, parent_session_id")


_COST_COLS = ("estimated_cost_usd", "actual_cost_usd", "cost_status", "billing_provider", "billing_mode")


def _session_cols(con):
    names = {r[1] for r in con.execute("PRAGMA table_info(sessions)")}
    return SESSION_COLS + "".join(", " + name for name in ("pinned", *_COST_COLS) if name in names)


def _session_flags(row):
    data = dict(row)
    data["archived"] = bool(data["archived"])
    if "pinned" in data:
        data["pinned"] = bool(data["pinned"])
    cost = row_cost(data)
    for key in _COST_COLS:
        data.pop(key, None)
    if cost:
        data["cost"] = cost
    return data


def _usd(value):
    """A finite, non-negative dollar amount (0.0 otherwise). Booleans are not money."""
    if isinstance(value, bool) or not isinstance(value, (int, float)) or value != value:
        return 0.0
    return float(value) if 0 <= value < float("inf") else 0.0


def row_cost(row):
    """The chat list's cost for one session, classified the way the chat header's ledger is (billing_kind):
    a subscription's rate-card estimate is "included", never a charge. None when Hermes recorded nothing."""
    if not any(row.get(key) not in (None, "") for key in _COST_COLS):
        return None
    est, act = _usd(row.get("estimated_cost_usd")), _usd(row.get("actual_cost_usd"))
    kind = billing_kind(row.get("billing_provider"), row.get("billing_mode") or "", row.get("cost_status"), est, act)
    api = act if act > 0 else est
    if kind == "unknown" or (kind == "priced" and api <= 0):
        return None
    return {"usd": round(api, 6) if kind == "priced" else 0.0, "included": kind == "included",
            "unknown": False, "included_api_usd": round(api, 6) if kind == "included" else 0.0}


_FTS_REBUILD_MARKERS = ("fts_rebuild_high_water", "fts_rebuild_progress",
                         "fts_tool_full_content_high_water")


def _fts_phrase(q):
    """A quoted FTS5 trigram literal, or None when the token is too short for trigram search."""
    if len(q) < 3:
        return None
    return '"' + q.replace('"', '""') + '"'


def _fts_ready(con):
    """The profile has a settled trigram index. A rebuild in progress is incomplete by design."""
    try:
        meta = dict(con.execute("SELECT key, value FROM state_meta WHERE key IN (?,?,?,?)",
                                ("fts_storage_version", *_FTS_REBUILD_MARKERS)))
    except sqlite3.Error:
        return False
    return (bool(meta.get("fts_storage_version"))
            and not any(marker in meta for marker in _FTS_REBUILD_MARKERS))


def _search_profile(con, pid, like, phrase, archived, source, limit, prefer_fts, scope=None):
    """One profile's title + recent-user-message matches, newest first.

    Hermes maintains a trigram FTS index over messages. Use it for a >=3-character token:
    the old LIKE subquery scanned every recent user message (78-100 ms on a 967 MB state.db
    here), while the index returns the same 400 most recent hits in about 1 ms. A short token,
    a missing/incomplete index, or an FTS error falls back to the original scan.
    """
    where = ["coalesce(hidden,0)=0", "archived=%d" % (1 if archived else 0),
             "1=1"]
    if scope == "chats":
        where.append("coalesce(source,'') NOT IN ('cron','oneshot','subagent','tool')")
    elif scope != "all":
        where.append("source NOT IN ('subagent','tool')")
    args = []
    if source:
        sources = _source_ids(source)
        where.append("source IN (" + ",".join("?" for _ in sources) + ")")
        args.extend(sources)
    ids = None
    if like is not None and phrase and prefer_fts and _fts_ready(con):
        try:
            ids = [r[0] for r in con.execute(
                "SELECT m.session_id FROM messages_fts_trigram f JOIN messages m ON m.id=f.rowid "
                "WHERE f.content MATCH ? AND m.role='user' AND m.content LIKE ? "
                "ORDER BY f.rowid DESC LIMIT 400", (phrase, like))]
        except sqlite3.Error:
            ids = None
    if like is None:
        pass
    elif ids:
        where.append("(title LIKE ? OR id IN (" + ",".join("?" for _ in ids) + "))")
        args.append(like)
        args.extend(ids)
    elif ids == []:
        where.append("title LIKE ?")
        args.append(like)
    else:
        where.append("(title LIKE ? OR id IN (SELECT session_id FROM messages WHERE role='user' "
                     "AND content LIKE ? ORDER BY id DESC LIMIT 400))")
        args.extend([like, like])
    sql = "SELECT %s FROM sessions WHERE %s ORDER BY last_active DESC LIMIT %d" % (
        _session_cols(con), " AND ".join(where), limit)
    out = []
    for r in con.execute(sql, args):
        d = _session_flags(r)
        d["profile"] = pid
        out.append(d)
    return out


def search_sessions(q, archived=False, limit=40, profile=None, source=None, prefer_fts=True, scope=None):
    """Title/preview search (and the archived list) straight from each state.db, read-only."""
    out = []
    cleaned = q.replace("%", "").replace("_", "") if q else ""
    like = "%" + cleaned + "%" if q else None
    phrase = _fts_phrase(cleaned) if cleaned else None
    for pid in profile_ids():
        if profile is not None and pid != profile:
            continue
        try:
            con = _ro(pid)
        except Exception:
            continue
        if con is None:
            continue
        try:
            out.extend(_search_profile(con, pid, like, phrase, archived, source, limit, prefer_fts, scope))
        except sqlite3.Error as e:
            log("search %s: %s" % (pid, e))
        finally:
            con.close()
    out.sort(key=lambda s: s.get("last_active") or 0, reverse=True)
    return with_mobile_origins(out[:limit])

UNREACHABLE = "Hermes is restarting; this will retry."


def set_session_flags(pid, ids, fields):
    """Apply one flag patch to many sessions of one profile, bounded and parallel.

    The gateway exposes a per-session PATCH. A phone selecting a page should not pay one
    round trip per row, so fan out here and return per-session outcomes instead of
    hiding a partial failure. The caller has already validated ids and fields.
    """
    def patch(sid):
        try:
            status, data = gw("PATCH", pid, "/api/sessions/" + sid, fields)
        except (OSError, http.client.HTTPException):
            return sid, UNREACHABLE  # the gateway is restarting or down: the phone keeps it and retries
        if status == 200:
            return sid, None
        if status in (502, 503, 504):
            return sid, UNREACHABLE
        message = data.get("error") if isinstance(data, dict) else None
        return sid, str(message or ("HTTP %d" % status))[:160]

    updated, errors = [], {}
    for sid, error in POOL.map(patch, ids):
        if error:
            errors[sid] = error
        else:
            updated.append(sid)
    if updated:
        invalidate_pages()
    return updated, errors


_INCLUDED_PROVIDERS = {"openai-codex", "copilot", "github-copilot", "claude-code"}


def billing_kind(provider, mode="", status=None, est=0.0, act=0.0):
    """included: a subscription or OAuth route (Hermes may still estimate an API-rate price for it, which
    nobody pays). priced: Hermes has a real or estimated price. unknown: local or custom routes with no price."""
    p = (provider or "").lower()
    if mode == "subscription_included" or status == "included" or "subscription" in p or p.endswith("-oauth") \
            or p in _INCLUDED_PROVIDERS:
        return "included"
    if (act or 0) > 0 or (est or 0) > 0 or status in ("estimated", "actual", "exact"):
        return "priced"
    return "unknown"


def cost_ledger(pid, sid):
    """Hermes's own per-model ledger for one chat: {(model, provider): {usd, api_usd, calls, kind}}."""
    con = _ro(pid)
    if con is None:
        return {}
    try:
        rows = con.execute(
            "SELECT model, billing_provider AS provider, MAX(billing_mode) AS mode, MAX(cost_status) AS status, "
            "SUM(api_call_count) AS calls, SUM(estimated_cost_usd) AS est, SUM(actual_cost_usd) AS act, "
            "SUM(input_tokens) AS input, SUM(output_tokens) AS output, SUM(cache_read_tokens) AS cached "
            "FROM session_model_usage WHERE session_id=? GROUP BY model, billing_provider", (sid,)).fetchall()
    except sqlite3.Error:
        return {}
    finally:
        con.close()
    out = {}
    for r in rows:
        est, act = float(r["est"] or 0), float(r["act"] or 0)
        kind = billing_kind(r["provider"], r["mode"] or "", r["status"], est, act)
        api = act if act > 0 else est
        out[(r["model"], r["provider"] or "")] = {
            "model": r["model"], "provider": r["provider"] or "", "kind": kind, "calls": int(r["calls"] or 0),
            "usd": api if kind == "priced" else 0.0, "api_usd": api,
            "input": int(r["input"] or 0), "output": int(r["output"] or 0), "cached": int(r["cached"] or 0)}
    return out


def cost_summary(entries):
    """What a person needs: what this cost, what was included in a plan, and whether anything is unpriced."""
    entries = list(entries)
    return {"usd": round(sum(e["usd"] for e in entries), 6),
            "included_api_usd": round(sum(e["api_usd"] for e in entries if e["kind"] == "included"), 6),
            "included": any(e["kind"] == "included" for e in entries),
            "unknown": any(e["kind"] == "unknown" for e in entries),
            "input": sum(e["input"] for e in entries), "output": sum(e["output"] for e in entries)}


def cost_delta(before, after):
    """The ledger rows a single turn added."""
    out = []
    for key, now in after.items():
        was = before.get(key)
        if was is None:
            out.append(now)
            continue
        d = {k: now[k] - was[k] for k in ("usd", "api_usd", "calls", "input", "output", "cached")}
        if d["calls"] > 0 or d["api_usd"] > 1e-9:
            out.append({**now, **d})
    return out


if turns is not None:
    # A reply's cost = Hermes's ledger after the turn minus before it (see bridge_turns.LEDGER).
    turns.LEDGER, turns.COST_SUMMARY, turns.COST_DELTA = (lambda pid, sid: cost_ledger(pid, sid)), cost_summary, cost_delta


def session_runtime(pid, sid):
    """What actually served the session's latest turn, from state.db — the proof the app shows."""
    con = _ro(pid)
    if con is None:
        return None
    try:
        r = con.execute("SELECT id, model, billing_provider, model_config, reasoning_tokens, input_tokens, "
                        "output_tokens, api_call_count, coalesce(last_activity_at, started_at) AS last_active "
                        "FROM sessions WHERE id=?", (sid,)).fetchone()
        if not r:
            return None
        d = dict(r)
        d["switch_state"] = turns.runtime_state(profile_home(pid), sid, pid) if turns else {}
        try:
            mc = json.loads(d.pop("model_config") or "{}")
        except ValueError:
            mc = {}
        rt = mc.get("gateway_runtime") or {}
        lock = mc.get("browser_model_lock") or {}
        d["provider"] = rt.get("provider") or d.get("billing_provider") or mc.get("provider") or ""
        d["fallback_active"] = bool(rt.get("fallback_active"))
        opts = lock.get("model_options") or {}
        d["lock"] = {"provider": lock.get("provider") or "", "model": lock.get("model") or "",
                     "effort": ((opts.get("reasoning") or {}).get("effort") or opts.get("reasoning_effort") or ""),
                     "confirmed": bool(lock.get("confirmed"))} if lock else None
        # The session's own setting (what session.mutate wrote; what the desktop shows and the next turn runs).
        d["policy"] = None
        try:
            row = con.execute("SELECT value FROM state_meta WHERE key=?", ("gateway.local_policy.v1:" + sid,)).fetchone()
            pol = (json.loads(row[0]) or {}).get("policy") or {} if row else {}
            cfg = json.loads(pol.get("config_json") or "{}") if pol else {}
            if pol:
                d["policy"] = {"model": pol.get("model") or (cfg.get("model") or {}).get("default") or "",
                               "provider": (cfg.get("model") or {}).get("provider") or "",
                               "effort": (cfg.get("agent") or {}).get("reasoning_effort") or ""}
        except (sqlite3.Error, ValueError, TypeError):
            pass
        # Hermes's own per-model ledger for this session: which models actually answered, with reasoning tokens.
        try:
            # One row per model + provider (Hermes keeps separate rows per endpoint / task).
            d["models_used"] = [dict(r) for r in con.execute(
                "SELECT model, billing_provider AS provider, SUM(api_call_count) AS calls, "
                "SUM(reasoning_tokens) AS reasoning_tokens, MAX(last_seen) AS last_seen "
                "FROM session_model_usage WHERE session_id=? GROUP BY model, billing_provider "
                "ORDER BY MAX(last_seen) DESC LIMIT 8", (sid,))]
        except sqlite3.Error:
            d["models_used"] = []
        # Who wrote the last real reply (not a background summary or title). When a plan runs out, Hermes falls
        # back to another model; this is how the app can say so instead of showing the model you picked.
        try:
            r = con.execute(
                "SELECT model, billing_provider AS provider, MAX(last_seen) AS at FROM session_model_usage "
                "WHERE session_id=? AND coalesce(task, '')='' GROUP BY model, billing_provider "
                "ORDER BY at DESC LIMIT 1", (sid,)).fetchone()
            d["last_answer"] = dict(r) if r and r["model"] else None
        except sqlite3.Error:
            d["last_answer"] = None
    finally:
        con.close()
    try:
        ledger = cost_ledger(pid, sid)
        d["cost"] = cost_summary(ledger.values())
        # Each model's own money: what was paid, or what a plan covered (API-price equivalent), and how.
        for u in d.get("models_used") or []:
            e = ledger.get((u.get("model"), u.get("provider") or ""))
            if e:
                u.update(usd=round(e["usd"], 6), api_usd=round(e["api_usd"], 6), kind=e["kind"],
                         input=e["input"], output=e["output"])
    except Exception:
        log("cost ledger read failed")
    return d


_health_history = deque(maxlen=8)
_health_lock = threading.Lock()
_last_probe = 0.0


def _signal(path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def _recent(value, now):
    try:
        age = now - datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
        return -5 <= age < 120
    except (TypeError, AttributeError, ValueError, OverflowError):
        return False


def gateway_phase(ok, api_state, state, life, now):
    fresh = _recent(state.get("updated_at"), now)
    state_name = str(state.get("gateway_state") or "").lower()
    api_state = str(api_state or "").lower()
    if ok and api_state in ("running", "healthy", "ready", "ok") and state_name != "draining":
        return "running"
    if fresh and state.get("restart_requested") is True:
        return "restarting"
    if api_state in ("starting", "restarting", "draining", "stopping"):
        return api_state
    if ok and api_state not in ("stopped", "down", "failed", "offline"):
        return "running"
    if fresh and state_name in ("starting", "restarting", "draining", "stopping"):
        return state_name
    if fresh and state_name == "stopped" and life.get("phase") != "running":
        return "stopped"
    if life.get("phase") == "exited" and _recent(life.get("exited_at"), now):
        return "restarting" if "restart" in str(life.get("exit_reason", "")).lower() else "stopped"
    if life.get("phase") == "running" and _recent(life.get("started_at"), now):
        pid = life.get("pid") or state.get("pid")
        return "stopped" if pid and not pid_alive(pid) else "starting"
    return "unavailable"


def image_attachments_supported():
    return bool(turns and turns.bridge_media.supported())


def health():
    global _last_probe
    started = time.monotonic()
    try:
        st, data = gw("GET", "default", "/health/detailed", timeout=4)
        info = data if isinstance(data, dict) else {}
        ok = st == 200
        reason = None if ok else "Gateway health returned HTTP %d" % st
    except (OSError, http.client.HTTPException, ValueError) as exc:
        info, ok = {}, False
        reason = "Gateway probe timed out" if isinstance(exc, TimeoutError) else "Gateway did not accept the connection"
    api_state = info.get("gateway_state") or info.get("status")
    now = time.time()
    phase = gateway_phase(ok, api_state, _signal(HERMES / "gateway_state.json"),
                          _signal(HERMES / "state" / "gateway.lifecycle.json"), now)
    with _health_lock:
        # Some supervisors gracefully stop then spawn a replacement without
        # declaring restart intent. Show that bounded handoff as waiting.
        if phase in ("unavailable", "stopped") and any(
            e["phase"] in ("draining", "stopping", "restarting") and 0 <= now - e["at"] < 45
            for e in _health_history
        ) and _health_history[-1]["phase"] in ("draining", "stopping", "restarting", "waiting"):
            phase = "waiting"
        if started >= _last_probe:
            _last_probe = started
            if not _health_history or _health_history[-1]["phase"] != phase:
                _health_history.append({"phase": phase, "at": now})
        history = list(reversed(_health_history))
    return {"ok": ok, "gateway_state": api_state, "phase": phase, "reason": reason,
            "image_attachments": image_attachments_supported(),
            "file_attachments": bool(turns),
            "max_file_bytes": turns.bridge_media.MAX_BYTES if turns else 0,
            "recent": history, "version": info.get("version"), "platforms": list((info.get("platforms") or {}).keys()),
            "inbox_reader": "native" if NATIVE_INBOX else "gateway", "inbox_fallback": INBOX_FALLBACK}


# Short-lived first-page cache shared by tabs/devices on this single-user bridge.
# Cursors are always evaluated fresh. Concurrent readers share the upstream fetch.
_page_lock = threading.Lock()
_pages = {}
_pending_pages = {}
_page_epoch = 0


def invalidate_pages():
    global _page_epoch
    with _page_lock:
        _page_epoch += 1
        _pages.clear()


def session_page(limit, cursor, only, exclude, telegram, compact=False, source=None):
    if cursor:
        return all_sessions(limit, cursor, only, exclude, telegram, compact, source)
    key = (limit, tuple(sorted(only or ())), tuple(sorted(exclude)), telegram, compact, source)
    with _page_lock:
        epoch = _page_epoch
        cached = _pages.get(key)
        if cached and time.monotonic() < cached[0]:
            return cached[1]
        flight = (_page_epoch, key)
        future = _pending_pages.get(flight)
        owner = future is None
        if owner:
            future = _pending_pages[flight] = Future()
    if not owner:
        return future.result()
    try:
        page = all_sessions(limit, None, only, exclude, telegram, compact, source)
        with _page_lock:
            if not page["errors"] and epoch == _page_epoch:
                if len(_pages) >= 24 and key not in _pages:
                    del _pages[next(iter(_pages))]
                _pages[key] = (time.monotonic() + 6, page)
        future.set_result(page)
        return page
    except Exception as error:
        future.set_exception(error)
        raise
    finally:
        with _page_lock:
            _pending_pages.pop(flight, None)



# ---------- Projects workspaces (opt-in, single owner) ----------
_WS_ID = re.compile(r"^[a-z0-9][a-z0-9_-]{0,63}$")
_WS_FILE_ID = re.compile(r"^[A-Za-z0-9_-]{1,80}$")
_WS_SID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$")
_WS_STORE = None
_WS_STORE_LOCK = threading.Lock()


def workspace_allowlist():
    """{project_id: frozenset(profile_ids)} from HERMES_MOBILE_WORKSPACES, or {} (feature off).
    Any malformed value turns the whole feature off rather than guessing."""
    raw = os.environ.get(WS_SETTING)
    if not raw:
        return {}
    try:
        doc = json.loads(raw)
        if not isinstance(doc, dict):
            return {}
        out = {}
        for project, bots in doc.items():
            if (not isinstance(project, str) or not _WS_ID.match(project) or not isinstance(bots, list)
                    or any(not isinstance(b, str) or not (b == "default" or PROFILE_RE.match(b)) for b in bots)):
                return {}
            out[project] = frozenset(bots)
        return out
    except (ValueError, RecursionError):
        return {}


def profile_protected(pid, explicit=False):
    """True when a bot must stay off the phone's operator-managed surfaces.

    Always protected: no API key (key_for) or the `# hermes-mobile: no-key` opt-out marker in its .env
    (the same marker the key watcher honours). On top of that, a NAME heuristic excludes private or
    special-purpose profiles (health, journal, trading, ...). `explicit=True` means the operator named this
    bot in the env list being evaluated (MANAGEABLE_BOTS, PERSONA_HOSTS, WORKSPACE_BOTS or WORKSPACES), and
    that skips only the name heuristic. Key and opt-out checks still apply. A bot nobody named is never
    reached through here."""
    if not key_for(pid):
        return True
    if OPT_OUT in env_text(profile_home(pid) / ".env"):
        return True
    if explicit:
        return False
    parts = set(re.split(r"[-_]", pid))
    return bool(parts & {"health", "journal", "journaling", "trading", "robinhood", "captains", "captain",
                         "wellness", "portfolio", "stocks", "trader", "doctor", "medical", "bacta", "finance",
                         "bank", "banking", "therapy", "secrets", "vault"})


def workspace_catalog():
    """{project_id: set(catalog bot_ids)} for the current valid catalog, or {} when unconfigured/unavailable.
    Uses the effective catalog (catalog + managed projects - archived ids)."""
    code, body = catalog_response()
    if code != 200:
        return {}
    try:
        doc = json.loads(body)
    except ValueError:
        return {}
    if not doc.get("configured"):
        return {}
    return {p["id"]: set(p.get("bot_ids") or []) for p in doc.get("projects") or []
            if isinstance(p.get("id"), str) and _WS_ID.match(p["id"])}


def workspace_owner_mode():
    """One owner-mode flag for workspaces and management: HERMES_MOBILE_OWNER_MANAGED=1."""
    return owner_managed()


def workspace_base_eligible():
    """Operator-defined eligible set, narrowed to live, unprotected profiles. HERMES_MOBILE_WORKSPACE_BOTS
    absent => union of the bots named in HERMES_MOBILE_WORKSPACES; malformed => empty (fail closed)."""
    raw = os.environ.get(WS_BOTS_SETTING)
    if raw is None:
        named = set().union(*workspace_allowlist().values()) if workspace_allowlist() else set()
    else:
        try:
            doc = json.loads(raw)
        except (ValueError, RecursionError):
            return set()
        if (not isinstance(doc, list) or len(doc) > 256
                or any(not isinstance(b, str) or not (b == "default" or PROFILE_RE.match(b)) for b in doc)):
            return set()
        named = set(doc)
    live = set(profile_ids()) - archived_live_bots()
    # Every bot in `named` came from an operator env list (WORKSPACE_BOTS, or the WORKSPACES allowlist when
    # WORKSPACE_BOTS is absent), so each one is explicitly named.
    return {b for b in named if b in live and not profile_protected(b, explicit=True)}


def workspace_eligible(project, catalog, base=None):
    """Eligible(P): base set, further narrowed by the catalog's bot_ids for P when that list is non-empty."""
    base = workspace_base_eligible() if base is None else base
    listed = catalog.get(project) or set()
    return sorted(b for b in base if not listed or b in listed)


def workspace_seed(store):
    """One-time seed of owner assignments from the legacy HERMES_MOBILE_WORKSPACES allowlist."""
    allow = workspace_allowlist()
    store.seed_assignments({p: sorted(b) for p, b in allow.items()})


def workspace_owner_grants(store, catalog):
    """Active grants in owner mode: stored assignment ∩ eligible, for projects in the current catalog."""
    workspace_seed(store)
    base = workspace_base_eligible()
    stored = store.all_assignments()
    grants = {}
    for project, bots in stored.items():
        if project in catalog:
            ok = set(bots) & set(workspace_eligible(project, catalog, base))
            if ok:
                grants[project] = ok
    return grants


def workspace_grants():
    """Live permission map {project_id: set(profile_ids)}. Operator mode: the owner's HERMES_MOBILE_WORKSPACES
    allowlist is the source of authority for which bot may use which project; it is narrowed, never widened,
    by: the project existing in the current catalog; the catalog's `bot_ids` when that list is non-empty (an
    empty/absent list means the catalog expresses no opinion, since it is display metadata and today's real
    catalogs carry none); and the profile being live and not protected. Owner mode (HERMES_MOBILE_OWNER_
    MANAGED=1): the stored owner assignment replaces the allowlist, with the same narrowing.
    Evaluated on every request."""
    if workspace_owner_mode():
        catalog = workspace_catalog()
        if not catalog:
            return {}
        try:
            return workspace_owner_grants(workspace_store(), catalog)
        except WorkspaceError:
            return {}
    allow = workspace_allowlist()
    if not allow:
        return {}
    catalog = workspace_catalog()
    live = set(profile_ids()) - archived_live_bots()
    grants = {}
    for project, bots in allow.items():
        if project not in catalog:
            continue
        listed = catalog[project]
        ok = {b for b in bots if (not listed or b in listed) and b in live and not profile_protected(b, explicit=True)}
        if ok:
            grants[project] = ok
    return grants


def workspace_store():
    global _WS_STORE
    with _WS_STORE_LOCK:
        if _WS_STORE is None:
            if workspaces_mod is None:
                raise WorkspaceError("Projects storage is unavailable.", 503)
            try:
                _WS_STORE = workspaces_mod.WorkspaceStore(STATE_DIR / "workspaces")
            except WorkspaceError:
                raise
            except Exception:
                raise WorkspaceError("Projects storage is unavailable.", 503)
        return _WS_STORE


def safe_name(name):
    """Final path component only, no controls; '' when nothing usable remains."""
    if not isinstance(name, str):
        return ""
    base = name.replace("\\", "/").rstrip("/").rsplit("/", 1)[-1].strip()
    base = "".join(c for c in base if c.isprintable() and c not in '\"\\')
    return "" if base in ("", ".", "..") else base[:200]


# ---------- projects that make themselves (Build 54) ----------
def autoprojects_profiles():
    """The bots the background pass may scan: the workspace base set (operator allowlist, live, unprotected),
    plus `default`. bridge_autoprojects re-filters out money and private bots before touching anything."""
    base = workspace_base_eligible()
    return sorted(set(base) | ({"default"} if "default" in profile_ids() and not profile_protected("default", True) else set()))


class _AutoEnv:
    """The live bridge, as bridge_autoprojects sees it. Every state touch goes through the bridge's own
    read-only helpers and stores; nothing here reaches into Hermes's files except to read chats and config."""

    lock = threading.Lock()

    def __init__(self):
        self.nonces = autoprojects.Nonces()

    @staticmethod
    def now():
        return time.time()

    @staticmethod
    def log(message):
        log("autoprojects: %s" % message)

    @staticmethod
    def profiles():
        return autoprojects_profiles()

    @staticmethod
    def owned(profile, cwd):
        """A money/private bot's project directory is its own, never pooled across profiles."""
        if autoprojects.is_money_bot(profile):
            return True
        if not cwd:
            return False
        try:
            return Path(cwd).resolve().is_relative_to(profile_home(profile).resolve())
        except (OSError, AttributeError):
            return False

    @staticmethod
    def ro(profile):
        return _ro(profile)

    @staticmethod
    def manage():
        return manage_overlay()

    @staticmethod
    def store():
        if workspaces_mod is None:
            raise WorkspaceError("Projects storage is unavailable.", 503)
        return workspace_store()

    def projects(self):
        code, body = catalog_response()
        if code != 200:
            return []
        try:
            return json.loads(body).get("projects") or []
        except ValueError:
            return []

    def catalog_ids(self):
        return {p["id"] for p in self.projects() if isinstance(p.get("id"), str)}

    @staticmethod
    def eligible(project):
        return workspace_eligible(project, workspace_catalog())

    @staticmethod
    def file_roots():
        return user_media_roots() + assistant_media_roots()

    @staticmethod
    def excluded_roots():
        """Never a project's files, whatever a chat named: this bridge's own state (its secret, devices and logs),
        Hermes's scratch and caches, the Mac's Library and Trash, and every private or money bot's home."""
        out = [STATE_DIR, HERMES / "mobile", HERMES / "cache", HOME / "Library", HOME / ".Trash"]
        for pid in profile_ids():
            if pid != "default" and (autoprojects.is_money_bot(pid) or profile_protected(pid)):
                out.append(profile_home(pid))
        return [str(p) for p in out]

    @staticmethod
    def vault_roots():
        """Obsidian vaults a project may take notes from (read-only): HERMES_MOBILE_VAULT (paths joined by ':'),
        else the vaults Obsidian itself lists in its obsidian.json, else the palace bot's notes. Inside the home."""
        raw = os.environ.get("HERMES_MOBILE_VAULT", "").strip()
        found = [Path(x).expanduser() for x in raw.split(":") if x.strip()] if raw else []
        if not found:
            try:
                doc = json.loads((HOME / "Library" / "Application Support" / "obsidian" / "obsidian.json").read_text())
                found = [Path(v["path"]) for v in (doc.get("vaults") or {}).values()
                         if isinstance(v, dict) and isinstance(v.get("path"), str)]
            except (OSError, ValueError, AttributeError):
                found = []
        if not found and (HERMES / "profiles" / "palace" / "notes" / ".obsidian").is_dir():
            found = [HERMES / "profiles" / "palace" / "notes"]
        out = []
        for v in found:
            try:
                real = v.resolve()
            except OSError:
                continue
            if real.is_dir() and real.is_relative_to(HOME.resolve()) and not autoprojects.private_path(str(real) + "/x"):
                out.append(str(real))
        return out[:4]

    @staticmethod
    def bodies(profile, session_id):
        return session_bodies(profile, session_id)

    @staticmethod
    def llm(profile, system, user):
        return autoprojects.llm_call(HERMES if profile == "default" else profile_home(profile), system, user,
                                     python=sys.executable)


_AUTO_ENV = None


def auto_env():
    global _AUTO_ENV
    if _AUTO_ENV is None:
        _AUTO_ENV = _AutoEnv()
    return _AUTO_ENV


_JOBS = None


def autoprojects_jobs():
    global _JOBS
    if _JOBS is None:
        _JOBS = autoprojects.Jobs()
    return _JOBS


def autoprojects_enabled():
    if autoprojects is None:
        return False
    return os.environ.get(autoprojects.SETTING, "1") != "0"


def autoprojects_start(kind, work):
    return autoprojects_jobs().start(kind, work)


def _autoprojects_loop():
    """Noticed and growing projects: a pass shortly after the bridge starts, then every RUN_EVERY (restarts
    included: detect() skips a pass that ran recently). The loop must never die."""
    if autoprojects is None or not autoprojects_enabled() or not autoprojects_profiles():
        return
    time.sleep(autoprojects.START_DELAY)
    while True:
        try:
            result = autoprojects.detect(auto_env())
            if result.get("created"):
                log("autoprojects: made %s" % ", ".join(c["title"] for c in result["created"]))
            for g in result.get("grown") or []:
                log("autoprojects: grew %s (+%d chats, %d files)" % (g.get("title"), g.get("chats") or 0, g.get("files") or 0))
        except Exception as exc:  # noqa: BLE001  (the loop must never die)
            log("autoprojects: pass failed (%s)" % type(exc).__name__)
        time.sleep(autoprojects.RUN_EVERY)


_QUICK = {}
_QUICK_LOCK = threading.Lock()


def autoprojects_turn_done(profile, sid):
    """A reply just finished: soon, check whether this chat plainly belongs to an existing project and link it
    (no LLM call; the next pass refreshes the project). One check per chat at a time, never more than one per
    QUICK_DELAY. Never raises."""
    if autoprojects is None or not autoprojects_enabled() or not isinstance(sid, str):
        return
    key = (profile, sid)
    with _QUICK_LOCK:
        now = time.time()
        if now - _QUICK.get(key, 0) < autoprojects.QUICK_DELAY:
            return
        _QUICK[key] = now
        for k, t in list(_QUICK.items()):
            if now - t > 3600:
                del _QUICK[k]

    def run():
        time.sleep(autoprojects.QUICK_DELAY)
        try:
            if profile in autoprojects_profiles():
                autoprojects.quick_link(auto_env(), profile, sid)
        except Exception as exc:  # noqa: BLE001  (a project check must never disturb chats)
            log("autoprojects: quick check failed (%s)" % type(exc).__name__)
    threading.Thread(target=run, name="autoprojects-quick", daemon=True).start()


def content_disposition(name):
    from urllib.parse import quote
    base = safe_name(name) or "file"
    ascii_name = base.encode("ascii", "replace").decode().replace("?", "_").replace(";", "_")
    return "attachment; filename=\"%s\"; filename*=UTF-8''%s" % (ascii_name, quote(base, safe=""))


ARTIFACT_NOTE = ("Project output: save any file you want to hand back only inside this directory: %s\n"
                 "For each saved file, add a line `MEDIA:<full path>` to your final reply.")


def restore_send_workspace(metadata, profile, sid):
    project = metadata.get("project")
    if not project:
        # Persona-only prompts had no artifact capture. Verify the link still exists before retry.
        if not owner_managed() or not manage_overlay().persona_for(profile, sid):
            raise turns.TurnError("The original persona is no longer linked to this chat.", 403)
        return dict(metadata, store=_NoStore())
    store = workspace_store()
    if profile not in workspace_grants().get(project, ()) or store.project_for(profile, sid) != project:
        raise turns.TurnError("The original project is no longer linked to this chat.", 403)
    return dict(metadata, store=store)


def prepare_workspace_turn(pid, sid, payload):
    """Scope for one turn, or None when the chat is not a project chat on a currently allowed pair.
    Raises WorkspaceError for an explicit project_context that does not match."""
    explicit = payload.get("project_context")
    if explicit is not None:
        project = explicit.get("project") if isinstance(explicit, dict) else explicit
        if not isinstance(project, str) or not _WS_ID.match(project):
            raise WorkspaceError("Bad project.", 400)
    grants = workspace_grants()
    if not any(pid in allowed for allowed in grants.values()):
        if explicit is not None:
            raise WorkspaceError("That chat doesn't belong to this project.", 403)
        return None
    store = workspace_store()
    linked = store.project_for(pid, sid)
    if explicit is not None:
        if pid not in grants.get(project, ()) or linked != project:
            raise WorkspaceError("That chat doesn't belong to this project.", 403)
    elif linked is None or pid not in grants.get(linked, ()):
        return None
    else:
        project = linked
    suffix, summary = store.context(project) if explicit is not None else ("", None)
    out_dir = store.artifact_dir()
    note = ARTIFACT_NOTE % out_dir
    suffix = (suffix + "\n\n" if suffix else "") + note
    if summary is not None:  # structured only: whether instructions and rules apply and file names, never the text
        rules = bool(summary.get("rules"))
        summary = {"project": project, "instructions": bool(summary.get("instructions")),
                   "files": [safe_name(n) for n in summary.get("files") or [] if safe_name(n)]}
        if rules:
            summary["rules"] = True  # Build 59; older phones read only instructions and files
    return {"store": store, "project": project, "output_dir": out_dir, "suffix": suffix, "summary": summary}


def uploads_dir():
    """Private store for resumable uploads (bridge_uploads)."""
    return STATE_DIR / "uploads"


def draft_scoped(pid, sid):
    """For a voice draft (bridge_lane_drafts): whether a send in this chat would carry a project or persona scope, the
    lane's deterministic agent case. The same reads as prepare_workspace_turn and persona_scope, but read-only: no
    artifact folder is made. Unsure counts as scoped: no draft, and the send runs as if none was sent."""
    try:
        grants = workspace_grants()
        if any(pid in allowed for allowed in grants.values()):
            linked = workspace_store().project_for(pid, sid)
            if linked is not None and pid in grants.get(linked, ()):
                return True
        return bool(owner_managed() and manage_overlay().persona_for(pid, sid))
    except Exception:
        return True


if turns is not None:
    turns.bridge_media.UPLOADS = uploads_dir()


_SCHEDULE = None
_SCHEDULE_LOCK = threading.Lock()


def schedule_store():
    """The scheduled-sends store, created on first use; None (logged) if the state dir can't hold it."""
    global _SCHEDULE
    with _SCHEDULE_LOCK:
        if _SCHEDULE is None:
            try:
                _SCHEDULE = bridge_schedule.Schedule(STATE_DIR)
            except (OSError, sqlite3.Error) as exc:
                log("Schedule store unavailable: %s" % type(exc).__name__)
                return None
        return _SCHEDULE


def _send_scheduled(row):
    pid, sid = row["profile"], row["session"]
    if pid not in profile_ids():
        raise bridge_schedule.ScheduleError("That bot isn't on this Mac anymore.")
    body = row["options"]
    turns.start_primary(pid, profile_home(pid), sid, row["text"], body, row["id"], body.get("project_context"),
                        admissions_dir(), lambda: persona_scope(pid, sid, prepare_workspace_turn(pid, sid, body)),
                        restore_send_workspace, allow_queue=True)
    log("Handed off a scheduled message in %s/%s" % (pid, sid[:12]))


def _schedule_loop():
    """Every 20 s: send scheduled messages whose time has come (only if any exist; one cheap indexed query)."""
    while True:
        time.sleep(20)
        if turns is None or not (STATE_DIR / "schedule" / "schedule.db").exists():
            continue
        store = schedule_store()
        if store is None:
            continue
        try:
            store.tick(_send_scheduled)
        except Exception as exc:  # noqa: BLE001  (the loop must never die)
            log("Schedule tick failed: %s" % type(exc).__name__)


def admissions_dir():
    # Deployments with a small system volume can place new receipts on a private data volume.
    override = os.environ.get("HERMES_MOBILE_ADMISSIONS_DIR")
    return Path(override) if override else STATE_DIR / "admissions"


def user_media_roots():
    """Where your own messages may point the phone at files: the Hermes home, plus the desktop app's composer
    folders (an image dropped into the desktop composer is saved there, not under the Hermes home)."""
    return [HERMES, *transcript.desktop_attachment_roots()]


def assistant_media_roots():
    """Where Hermes's own replies may point a phone at files: the Mac user's home (secrets excluded by
    bridge_transcript). HERMES_MOBILE_REPLY_FILES=hermes keeps replies inside the Hermes home only."""
    if os.environ.get("HERMES_MOBILE_REPLY_FILES", "").strip().lower() == "hermes":
        return []
    return [HOME]


def project_timeline_message(message):
    """One mobile timeline row. Reasoning and unbounded tool bodies stay on the Mac."""
    return transcript.project_timeline_message(message, user_media_roots(), assistant_media_roots())


def delegation_usage(pid, ids):
    """{delegation_id: {task_index: {"input": n, "output": n, "model": str}}} from Hermes's async_delegations.
    Only token counts and the model leave the Mac: a subagent's own cost is left off because a subscription
    route's rate-card estimate is not a charge (see billing_kind)."""
    if not ids or pid is None:
        return {}
    try:
        con = _ro(pid)
    except (sqlite3.Error, OSError, ValueError):
        return {}
    if con is None:
        return {}
    out = {}
    try:
        ids = sorted(ids)[:50]
        rows = con.execute("SELECT delegation_id, result_json FROM async_delegations WHERE delegation_id IN (%s)"
                           % ",".join("?" for _ in ids), ids).fetchall()
    except sqlite3.Error:
        rows = []
    finally:
        con.close()
    for did, raw in rows:
        try:
            results = (json.loads(raw or "null") or {}).get("results") or []
        except (ValueError, AttributeError):
            continue
        tasks = {}
        for r in results if isinstance(results, list) else []:
            if not isinstance(r, dict) or type(r.get("task_index")) is not int:
                continue
            t = r.get("tokens") if isinstance(r.get("tokens"), dict) else {}
            entry = {k: t[k] for k in ("input", "output") if type(t.get(k)) is int and t[k] >= 0}
            if isinstance(r.get("model"), str) and r["model"]:
                entry["model"] = r["model"][:80]
            if entry:
                tasks[r["task_index"]] = entry
        if tasks:
            out[did] = tasks
    return out


def with_delegation_usage(rows, pid):
    """Put each finished subagent's token counts on its activity card."""
    wanted = {i["delegation"] for r in rows for i in r.get("activity") or () if i.get("delegation")}
    usage = delegation_usage(pid, wanted)
    for r in rows:
        for item in r.get("activity") or ():
            task = usage.get(item.pop("delegation", None), {}).get(item.get("index"))
            item.pop("index", None)
            if task:
                if "input" in task:
                    item["tokens_in"] = task["input"]
                if "output" in task:
                    item["tokens_out"] = task["output"]
                if not item.get("model") and task.get("model"):
                    item["model"] = task["model"]
    return rows


def timeline_bytes(messages, has_more=None, next_offset=None, pid=None):
    rows = with_delegation_usage([row for row in (project_timeline_message(m) for m in messages) if row], pid)
    doc = {"data": rows}
    if has_more is not None:
        doc["has_more"] = bool(has_more)
        doc["next_offset"] = next_offset
    return json.dumps(doc, ensure_ascii=False, separators=(",", ":")).encode()


def timeline_page(raw, pid=None):
    """Return exactly the rows consumed by the mobile timeline, retaining pagination positions."""
    return timeline_bytes(json.loads(raw)["data"], pid=pid)


def resume_target(db, session_id, path=None):
    """The session a resume should read: a compacted or continued chat resolves to its live descendant.

    Installed Hermes releases dropped SessionDB.resolve_resume_session_id (hermes_state is a deprecated shim).
    Use it when present; else the storage interface's read-only lineage lookup on the same state.db;
    else the id as given. Read-only throughout; never raises for a missing API."""
    resolve = getattr(db, "resolve_resume_session_id", None)
    if callable(resolve):
        return resolve(session_id) or session_id
    if path is not None:
        try:
            from persistence_assembly import open_persistence_reader
            with open_persistence_reader(Path(path)) as reader:
                return str(reader.lineage.resolve_resume_target(session_id) or session_id)
        except Exception:
            pass
    return session_id


def session_bodies(pid, session_id):
    return list(_session_body_rows(pid, session_id, all_pages=False))


def _session_body_rows(pid, session_id, *, all_pages):
    """Read older pages only when a requested attachment was absent from newer history."""
    if not NATIVE_INBOX or not session_id or any(c in session_id for c in "/\\\x00") or len(session_id) > 200:
        return
    from gateway.platforms.api_server import APIServerAdapter
    path = profile_home(pid) / "state.db"
    if not path.is_file():
        return
    with closing(open_session_db(path)) as db:
        if not db.get_session(session_id):
            return
        active = resume_target(db, session_id, path)
        offset = 0
        while True:
            # Match the phone's first page for recent files. Keep large scans efficient for old ones.
            limit = 100 if all_pages and offset == 0 else 1000
            rows = db.get_messages(active, limit=limit, offset=offset, latest=True,
                                   include_compacted=True, include_ancestors=True)
            for row in (reversed(rows) if all_pages else rows):
                shaped = APIServerAdapter._message_response(row)
                yield shaped.get("role") or row.get("role") or "user", transcript.content_text(shaped.get("content"))
            if not all_pages or len(rows) < limit:
                return
            offset += len(rows)



def native_timeline_page(pid, session_id, limit, offset, latest):
    """Project before serializing. Hermes owns lineage, display filtering and pagination."""
    if not NATIVE_INBOX or not session_id or any(c in session_id for c in "/\\\x00") or len(session_id) > 200:
        return None
    from gateway.platforms.api_server import APIServerAdapter
    path = profile_home(pid) / "state.db"
    if not path.is_file():
        return None
    with closing(open_session_db(path)) as db:
        if not db.get_session(session_id):
            return None
        active = resume_target(db, session_id, path)
        # One extra raw row tells the phone whether another page exists. Projected pages are shorter
        # (hidden tool rows are dropped), so the phone cannot infer this from the row count.
        probe = None if limit is None else limit + 1
        # include_compacted: the DISPLAY history, as the desktop app reads it. Without it a compacted chat
        # shows only the person's own messages (Hermes keeps those verbatim) and none of the answers.
        rows = db.get_messages(active, limit=probe, offset=offset, latest=latest,
                               include_compacted=True, include_ancestors=True)
        if limit is not None and len(rows) > limit:
            page, has_more = rows[-limit:], True
        else:
            page, has_more = rows, False
        return timeline_bytes([APIServerAdapter._message_response(row) for row in page],
                              has_more=has_more, next_offset=offset + (limit or 0), pid=pid)


def lane_history_rows(pid, home, session_id):
    """The fast voice lane's history seed (bridge_lane_context): the chat's newest raw rows, oldest first, read-only
    and exactly the way native_timeline_page reads a chat for the phone."""
    if not NATIVE_INBOX or not session_id or any(c in session_id for c in "/\\\x00") or len(session_id) > 200:
        return []
    path = Path(home) / "state.db"
    if not path.is_file():
        return []
    with closing(open_session_db(path)) as db:
        if not db.get_session(session_id):
            return []
        active = resume_target(db, session_id, path)
        return db.get_messages(active, limit=bridge_lane_context.READ_ROWS, latest=True,
                               include_compacted=True, include_ancestors=True)


# ---------- HTTP ----------
def _bounded_int(raw, default, low, high):
    try:
        return max(low, min(int(raw or default), high))
    except (TypeError, ValueError):
        return default


GZIP_MIN_BYTES = 1024          # below one packet the header and CPU cost more than they save
GZIP_LEVEL = 5                 # measured in Benchmarks/response_bytes.py: most of level 9's saving at a fraction of its CPU
GZIP_TYPES = ("application/json", "text/")


def diagnostics_kind(path):
    """The kind of report a path takes, or None. Without its switch Standby's path is unknown, its size limit too."""
    kind = bridge_diagnostics.PATHS.get(path)
    return None if kind == "standby" and not bridge_standby.enabled(STATE_DIR) else kind


class H(BaseHTTPRequestHandler):
    server_version = "HermesMobile/1"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        log(fmt % args)

    def log_request(self, code="-", size="-"):
        # Successful polls (every few seconds per open app) were most of the log and buried the lines that explain
        # a missing reply or notification. Errors, and every other request, are still logged.
        if str(code)[:1] in ("2", "3") and QUIET_POLL.match(self.path or ""):
            return
        if bridge_identity.ROUTE.match(urlsplit(self.path or "").path):
            return log("Bot identity request: %s" % code)
        super().log_request(code, size)

    def _send_ranged(self, path, ctype):
        """Stream a file, honoring a single Range so the phone can scrub video without downloading it all."""
        try:
            size = path.stat().st_size
        except OSError:
            return self.send(404, {"error": "That file is not in this chat."})
        start, end = 0, size - 1
        status = 200
        header = self.headers.get("Range") or ""
        if header.startswith("bytes=") and "," not in header:
            spec = header[6:]
            try:
                match = re.fullmatch(r"([0-9]*)-([0-9]*)", spec)
                if not match or not any(match.groups()):
                    raise ValueError
                a, b = match.groups()
                if a == "" and b:  # the last N bytes
                    n = int(b)
                    start = max(0, size - n)
                else:
                    start = int(a or 0)
                    end = min(int(b), size - 1) if b else size - 1
                if not 0 <= start <= end < size:
                    raise ValueError
                status = 206
            except ValueError:
                self.send_response(416)
                self.send_header("Content-Range", "bytes */%d" % size)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
        length = end - start + 1
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(length))
        if status == 206:
            self.send_header("Content-Range", "bytes %d-%d/%d" % (start, end, size))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        if self.command == "HEAD":
            return
        with open(path, "rb") as f:
            f.seek(start)
            left = length
            while left:
                chunk = f.read(min(left, 1024 * 1024))
                if not chunk:
                    break
                self.wfile.write(chunk)
                left -= len(chunk)

    def send(self, code, body=b"", ctype="application/json", close=False, validator=None):
        if (self.command in ("POST", "PATCH", "DELETE") and 200 <= code < 300
                and urlsplit(self.path).path != "/m/sessions/flags"
                and not urlsplit(self.path).path.endswith("/send-receipt")):
            invalidate_pages()
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
        encoded = code != 304 and self._compressible(len(body), ctype)
        if encoded:
            # mtime=0 keeps identical bodies byte-identical, so the bytes on the wire stay cacheable.
            body = gzip.compress(body, compresslevel=GZIP_LEVEL, mtime=0)
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        if encoded:
            self.send_header("Content-Encoding", "gzip")
        if code != 304:
            self.send_header("Content-Length", str(len(body)))
        if validator:
            self.send_header("ETag", validator)
        variant = "X-Hermes-Preview" if ctype.startswith("image/") else "X-Hermes-Transcript"
        vary = ([variant, "Authorization"] if validator else []) + (
            ["Accept-Encoding"] if ctype.startswith(GZIP_TYPES) else [])
        if vary:
            self.send_header("Vary", ", ".join(vary))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        if close:
            self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _compressible(self, size, ctype):
        """JSON and text replies of a useful size, for a client that asked for gzip. Tailscale Serve
        forwards bytes as they are, so without this a transcript page crosses cellular uncompressed."""
        if size < GZIP_MIN_BYTES or not ctype.startswith(GZIP_TYPES):
            return False
        wildcard = False
        for part in (self.headers.get("Accept-Encoding") or "").lower().split(","):
            name, _, params = part.strip().partition(";")
            name = name.strip()
            if name not in ("gzip", "*"):
                continue
            quality = params.strip().replace(" ", "")
            weight = re.fullmatch(r"q=(0(?:\.[0-9]{0,3})?|1(?:\.0{0,3})?)", quality)
            accepted = not quality or (weight is not None and float(weight[1]) > 0)
            if name == "gzip":
                return accepted
            wildcard = accepted
        return wildcard

    def body(self):
        return getattr(self, "_body", b"")

    def _read_body(self):
        """Read the declared body before anything else, so no reply can leave unread bytes on a
        keep-alive connection (tailscale serve pools one upstream connection across clients; leftover
        bytes would be parsed as somebody else's request). Returns False after answering a bad body."""
        self._body = b""
        if self.headers.get("Transfer-Encoding"):
            self.close_connection = True
            self.send(400, {"error": "Chunked bodies are not supported."}, close=True)
            return False
        raw = self.headers.get("Content-Length") or "0"
        try:
            n = int(raw)
        except ValueError:
            n = -1
        path = urlsplit(self.path).path
        auth = path in ("/m/pair", "/m/login") or path.startswith("/m/devices")
        scoped = auth or path.startswith(("/m/workspace", "/m/manage", "/m/autoprojects", "/m/local/"))
        cap = 4096 if auth else WS_MAX_BODY if scoped else MAX_BODY
        if diagnostics_kind(path):
            cap = bridge_diagnostics.MAX_BODY
            scoped = True
        if bridge_identity.ROUTE.match(path):
            cap = bridge_identity.MAX_BODY
            if n > cap:
                self.close_connection = True
                self.send(413, {"error": "This identity request is too large.", "code": "too_long"}, close=True)
                return False
        if n < 0 or n > cap:
            self.close_connection = True
            self.send(413 if n > cap else 400, {"error": "Bad request body."}, close=True)
            return False
        # A declared body that never arrives must not hold a handler thread for the life of the socket.
        if n:
            self.connection.settimeout(WS_BODY_TIMEOUT if scoped else BODY_TIMEOUT)
        try:
            self._body = self.rfile.read(n) if n else b""
            if len(self._body) != n:
                self.close_connection = True
                self.send(400, {"error": "Request body ended early."}, close=True)
                return False
        except OSError:
            self.close_connection = True
            self.send(408, {"error": "Request timed out."}, close=True)
            return False
        finally:
            if n:
                self.connection.settimeout(None)
        return True

    def authed(self):
        h = self.headers.get("Authorization") or ""
        self.registry_busy = False
        try:
            self.device_claims = token_claims(h[7:].strip()) if h.startswith("Bearer ") else None
        except RegistryBusy as exc:
            log("device registry busy (%s); answered 503, not 401" % exc)
            self.registry_busy, self.device_claims = True, None
        return self.device_claims is not None

    def login_elevates_to_owner(self):
        """A password login mints owner scope ONLY over the verified Tailscale Serve path for the one configured
        owner identity. Every condition must hold; anything missing or ambiguous fails closed (ordinary token):
          - owner mode on (HERMES_MOBILE_OWNER_MANAGED=1) and HERMES_MOBILE_OWNER_LOGIN set;
          - the operator asserts Tailscale Serve is the only remote path (HERMES_MOBILE_TRUST_TAILSCALE_SERVE=1);
          - the bridge listens on loopback only and this connection came from loopback (i.e. from serve);
          - exactly one Tailscale-User-Login header, equal to the owner identity, and no Funnel marker.
        Tailscale Serve removes client-supplied Tailscale-User-* headers and sets its own, and sets none for
        Funnel or tagged-node traffic, so a remote client cannot claim the identity. A local Mac process could,
        but it can already read the bridge secret; local issuance is `--issue-token NAME --owner`."""
        want = (os.environ.get("HERMES_MOBILE_OWNER_LOGIN") or "").strip().lower()
        if not (owner_managed() and want and os.environ.get("HERMES_MOBILE_TRUST_TAILSCALE_SERVE") == "1"):
            return False
        loop = ("127.0.0.1", "::1", "localhost")
        if os.environ.get("HERMES_MOBILE_BIND", "127.0.0.1") not in loop:
            return False
        if not self.client_address or self.client_address[0] not in ("127.0.0.1", "::1"):
            return False
        got = self.headers.get_all("Tailscale-User-Login") or []
        if len(got) != 1 or self.headers.get("Tailscale-Funnel-Request") is not None:
            return False
        return hmac.compare_digest(got[0].strip().lower().encode(), want.encode())

    def owner_ok(self):
        """Valid bearer AND owner scope: owner mode on, token own == 1, iat >= owner epoch."""
        h = self.headers.get("Authorization") or ""
        if not (owner_managed() and h.startswith("Bearer ")):
            return False
        try:
            return bridge_owner.claims_are_owner(token_claims(h[7:].strip()), owner_dir())
        except RegistryBusy:
            return False

    def route(self):
        if not self._read_body():
            return
        u = urlsplit(self.path)
        path, q = u.path, {k: v[-1] for k, v in parse_qs(u.query).items()}
        if path == "/m/ping":
            return self.send(200, {"ok": True, "app": "hermes-mobile-bridge", "version": 1})
        if path == "/m/login" and self.command == "POST":
            return self.login()
        if path == "/m/pair" and self.command == "POST":
            data = self.json_body()
            token = make_token(str(data.get("device") or "Paired phone")[:60], method="pair", pair_code=data.get("code"))
            if token is None:
                return self.send(401, {"error": "Pairing code expired or already used. Request another code."})
            return self.send(200, {"token": token, "ttl": TOKEN_TTL})
        if path == "/m/local/autoprojects/from-chat" and self.command == "POST":
            # Hermes's own `hm-project` CLI on this Mac: loopback only, signed with a key derived from the
            # bridge secret, so no bearer token or PIN is needed and no remote client can reach it.
            return self.auto_local_route()
        if path in ("/m/local/autoprojects/detect", "/m/local/autoprojects/refresh") and self.command == "POST":
            return self.auto_local_route()
        if path.startswith("/m/local/autoprojects/jobs/") and self.command == "GET":
            return self.auto_local_route()
        if not self.authed():
            if self.registry_busy:
                return self.send(503, {"error": "Your Mac is busy for a moment. Trying again.", "retry": True})
            return self.send(401, {"error": "Sign in again."})
        if path.startswith("/m/voice/"):
            return bridge_voice.route(self, path, STREAMS, turns.get_turn if turns else None)
        if path == "/m/capabilities" and self.command == "GET":
            features = ["device_grants", "pair_code", "push_v1", "push_v2", "gateway_battery_v1"]
            if turns and bridge_voice.HEALTH.available():
                features.append("voice_v1")
                if bridge_standby.enabled(STATE_DIR):
                    features.extend(bridge_standby.FEATURES)  # POST /m/diagnostics/standby, GET /m/standby/config
            if turns and bridge_lane_drafts.enabled():
                features.append(bridge_lane_drafts.FEATURE)  # POST/DELETE /m/voice/sessions/<vs>/draft
            push_config = bridge_push.Config.from_env()
            if isinstance(push_config, bridge_push.relay.RelayConfig):
                features.append("push_relay_v1")
            elif isinstance(push_config, bridge_push.Config) and turns:
                features.append(bridge_live_activity.FEATURE)  # POST /m/push/activity: Live Activity tokens
            if turns:
                features.append("replay_checkpoint")
                features.append(bridge_context.FEATURE)  # GET /m/chat/<bot>/<chat>/context, POST .../context/compact
            if image_attachments_supported():
                features.append("image_attachments_v1")
            if turns:
                features.append("file_attachments_v1")
            if turns:
                features.append("queue_controls_v1")  # GET/POST /m/chat/<bot>/<chat>/queue
                features.append("resumable_uploads_v1")
                if turns.digests_enabled():
                    features.append("media_digest_v1")  # videos and audio are digested on the Mac; status events show progress
                features.append("hermes_projects_v1")  # Hermes's own Projects: GET /m/projects/<id>/chats, POST /m/chat/<bot>/new {project}
                features.append("clarify_v1")
                features.append("schedule_v1")  # POST /m/chat/<bot>/<chat>/schedule|scheduled|unschedule  # Hermes's questions answered from the phone: POST /m/turns/<id>/clarify  # POST /m/uploads, GET/PATCH /m/uploads/<id>  # GET/POST /m/chat/<bot>/<chat>/queue
            features.append("restart_v1")  # POST /m/restart {target: hermes|bridge, now}
            features.append("drafts_v1")  # GET/PUT/DELETE /m/drafts: the phone's unsent drafts, backed up here
            features.append("diagnostics_v1")  # POST /m/diagnostics/scroll: scroll counts, kept on this Mac
            features.append("addons_v1")  # owner only: GET /m/addons/catalog|detail|scan|action/<id>, POST install|uninstall|enable|update
            if autoprojects_enabled():
                features.append("auto_projects_v1")  # GET/POST /m/autoprojects, POST /m/autoprojects/from-chat
            if workspaces_mod is not None:
                features.append("project_rules_v1")  # PUT /m/workspaces/<p>/rules, DELETE /m/workspaces/<p>/chats
            if autoprojects is not None:
                features.append("local_cli_v1")  # signed loopback CLI: POST /m/local/autoprojects/from-chat
            owner = self.owner_ok()
            identity_available = bridge_identity.available()
            if identity_available:
                features.append(bridge_identity.FEATURE)
            return self.send(200, {"protocol": 2, "features": features,
                                   "can_edit_identity": owner and identity_available,
                                   "battery": bridge_battery.cached(),
                                   "device_id": self.device_claims["did"], "manage_devices": owner,
                                   "can_restart": owner, "can_manage_addons": owner, "bridge_id": bridge_id()})
        if path == "/m/restart" and self.command == "POST":
            return self.restart_route()
        if path.startswith("/m/addons/"):
            return self.addons_route(path, q)
        if path == "/m/devices" or path.startswith("/m/devices/"):
            return self.device_route(path)
        if path == "/m/push" or path.startswith("/m/push/"):
            return self.push_route(path)
        kind = diagnostics_kind(path)
        if kind and self.command == "POST":
            # Phone measurements only: no chat content.
            problem = {"error": "Not a %s diagnostics report." % kind}
            try:
                size = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                size = -1
            if not 0 < size <= bridge_diagnostics.MAX_BODY:
                return self.send(413, problem, close=True)
            if not bridge_diagnostics.store(STATE_DIR / "diagnostics" / (kind + ".jsonl"), self.json_body(), kind=kind):
                return self.send(400, problem)
            return self.send(200, {"ok": True})
        if path == bridge_standby.CONFIG_PATH and self.command == "GET" and bridge_standby.enabled(STATE_DIR):
            bridge_voice.warm_up()
            return self.send(200, {"v": 1, "tuning": bridge_standby.tuning(STATE_DIR / bridge_standby.FILE)})
        if path == "/m/projects":
            return self.projects_route(u)
        if path.startswith("/m/autoprojects"):
            return self.autoprojects_route(path, q)
        m = re.match(r"^/m/projects/([a-z0-9][a-z0-9_-]{0,63})/chats$", path)
        if m:
            return self.hermes_project_chats(m.group(1))
        if path == "/m/manage" or path.startswith("/m/manage/"):
            return self.manage_route(path, q)
        if path == "/m/workspaces" or path.startswith(("/m/workspaces/", "/m/workspace-artifacts", "/m/workspace-file/")):
            return self.workspace_route(path, q)
        if path == "/m/sessions/flags" and self.command == "POST":
            return self.session_flags()
        if path.startswith("/m/pins/"):
            return self.pins_route(path)
        if path == "/m/drafts":
            return self.drafts_route(q)
        if self.command == "GET":
            if path == "/m/health":
                return self.send(200, health())
            if path == "/m/bots":
                return self.send(200, {"bots": bots()})
            if path == "/m/commands":
                pid = q.get("profile") or "default"
                if pid not in profile_ids():
                    return self.send(404, {"error": "unknown bot"})
                catalog = transcript.skill_catalog(profile_home(pid))
                return self.send(200, {"commands": transcript.phone_commands(),
                                       "skills": [row["name"] for row in catalog],
                                       "skill_details": catalog})
            if path == "/m/status":
                why = "it answered with an error"
                try:
                    d = status_payload(q.get("refresh") == "providers")
                except Exception as e:
                    d, why = None, "%s: %s" % (type(e).__name__, str(e)[:120])
                if d is None:
                    return self.send(503, {"error": "The Hermes status dashboard on your Mac (%s) isn't answering: %s."
                                                    % (STATUS_URL, why)})
                return self.send(200, d)
            if path in ("/m/sessions", "/m/telegram", "/m/desktop", "/m/archived"):
                limit = _bounded_int(q.get("limit"), 40, 1, 100)
                only = set(q["profile"].split(",")) if q.get("profile") else None
                exclude = tuple(x for x in q.get("exclude", "").split(",") if x)
                page = session_page(limit, q.get("cursor"), only, exclude, path == "/m/telegram", q.get("view") == "compact", {"/m/desktop": "desktop", "/m/archived": "archived"}.get(path))
                return self.send(200, bridge_pins.with_pin_counts(page, pin_store()))
            if path == "/m/search":
                found = search_sessions(q.get("q", "").strip(), archived=q.get("archived") == "1", profile=q.get("profile"), source=q.get("source"), scope=q.get("scope"))
                return self.send(200, bridge_pins.with_pin_counts({"data": found}, pin_store()))
            m = re.match(r"^/m/runtime/([^/]+)/([^/]+)$", path)
            if m:
                d = session_runtime(m.group(1), m.group(2)) if (m.group(1) == "default" or PROFILE_RE.match(m.group(1))) else None
                return self.send(200 if d else 404, d or {"error": "not found"})
        if path.startswith("/m/p/"):
            return self.proxy(path, u.query)
        if path == "/m/skills" and self.command == "POST":
            return self.skill_route()
        if path.startswith("/m/chat/") or path.startswith("/m/turns") or path.startswith("/m/uploads"):
            return self.chat_route(path, q)
        self.send(404, {"error": "not found"})

    def restart_route(self):
        """Owner only: restarting Hermes interrupts or delays every chat on the Mac, not just this phone's."""
        if not self.owner_ok():
            return self.send(403, {"error": "Only the phone that owns this Mac can restart Hermes."})
        data = self.json_body()
        target = data.get("target") if isinstance(data, dict) else None
        now = isinstance(data, dict) and data.get("now") is True
        if target == "hermes":
            status, body = bridge_restart.restart_hermes(HERMES, now=now)
        elif target == "bridge":
            status, body = bridge_restart.restart_bridge()
        else:
            return self.send(400, {"error": "target must be hermes or bridge"})
        log("restart %s requested from the phone (%s): %s" % (target, body.get("mode", "-"), status))
        return self.send(status, body)

    def addons_route(self, path, q):
        """Owner only: add-ons change what every chat on this Mac can do. Logic lives in bridge_addons."""
        if not self.owner_ok():
            return self.send(403, {"error": bridge_addons.OWNER_ONLY})
        data = self.json_body() if self.command == "POST" else {}
        get = (lambda k: q.get(k)) if self.command == "GET" else (lambda k: data.get(k))
        pid = get("profile") or "default"
        if not isinstance(pid, str) or pid not in profile_ids():
            return self.send(404, {"error": "That bot isn't on this Mac."})
        home = profile_home(pid)
        kind, ident = get("kind"), get("id")
        verb = path[len("/m/addons/"):]
        A = bridge_addons
        try:
            if self.command == "GET" and verb == "catalog":
                return self.send(200, A.catalog(home, pid, kind, q.get("q") or ""))
            if self.command == "GET" and verb == "detail":
                return self.send(200, A.detail(home, pid, kind, ident))
            if self.command == "GET" and verb == "scan":
                return self.send(200, A.scan(home, pid, kind, ident))
            if self.command == "GET" and verb.startswith("action/"):
                return self.send(200, A.action_status(verb[len("action/"):]))
            if self.command == "POST" and verb == "install":
                return self.send(200, A.install(home, pid, kind, ident, env=data.get("env"),
                                                scan_id=data.get("scan_id"), consent=data.get("consent") is True))
            if self.command == "POST" and verb == "uninstall":
                return self.send(200, A.uninstall(home, pid, kind, ident))
            if self.command == "POST" and verb == "enable":
                return self.send(200, A.enable(home, pid, kind, ident, data.get("enabled")))
            if self.command == "POST" and verb == "update":
                return self.send(200, A.update(home, pid, kind, ident, consent=data.get("consent") is True))
        except A.AddonError as e:
            log("add-ons %s %s %s/%s: %s" % (self.command, verb, kind, ident, e.code))
            return self.send(e.code, {"error": e.message})
        except Exception as e:
            log("add-ons %s %s failed: %s" % (self.command, verb, type(e).__name__))
            return self.send(502, {"error": "Hermes couldn't do that just now."})
        return self.send(404, {"error": "not found"})

    def device_route(self, path):
        current = self.device_claims["did"]
        if path == "/m/devices/current" and self.command == "DELETE":
            target = current
        else:
            if not self.owner_ok():
                return self._err(403, "Owner sign-in required.", "owner_required")
            if path == "/m/devices" and self.command == "GET":
                return self.send(200, {"devices": devices().active()})
            if path == "/m/devices/pair-code" and self.command == "POST":
                return self.send(201, devices().offer())
            match = re.fullmatch(r"/m/devices/([0-9a-f]{32})", path)
            if self.command != "DELETE" or not match:
                return self.send(404, {"error": "Unknown device action."})
            target = match.group(1)
        devices().revoke(target)
        STREAMS.revoked(target)
        live_activities().forget_device(target)
        return self.send(200, {"ok": True})

    def push_route(self, path):
        """The phone's APNs token, whether the app is on screen (and which chat), what it wants to hear about and
        which chats it opened. Any signed-in device may manage its own."""
        did = self.device_claims["did"]
        d = self.json_body()
        if path == "/m/push/token" and self.command == "POST":
            token, env, account, topic = d.get("token"), d.get("environment"), d.get("account"), d.get("topic")
            if (not isinstance(token, str) or not bridge_push.TOKEN_RE.fullmatch(token)
                    or not isinstance(env, str) or env not in bridge_push.HOSTS or not isinstance(account, str)
                    or not bridge_push.ACCOUNT_RE.fullmatch(account)
                    or (topic is not None and (not isinstance(topic, str) or not bridge_push.TOPIC_RE.fullmatch(topic)))):
                return self.send(400, {"error": "Bad push registration."})
            # Newer apps name their own bundle ID (the APNs topic); older ones leave it to HERMES_MOBILE_APNS_TOPIC.
            client_filters = d.get("client_filters", False)
            if not isinstance(client_filters, bool):
                return self.send(400, {"error": "Bad push registration."})
            config = bridge_push.Config.from_env()
            relay_mode = isinstance(config, bridge_push.relay.RelayConfig)
            relay = d.get("relay") if relay_mode else None
            if relay is not None and (topic != "wtf.zayd.hermesmobile" or
                                      not bridge_push.relay.valid_registration(relay, token, env)):
                return self.send(400, {"error": "Bad relay registration."})
            if not devices().set_push_token(did, token, env, account, topic, client_filters, relay):
                return self.send(401, {"error": "Sign in again."})
            return self.send(200, {"ok": True, "enabled": bool(relay) if relay_mode else config is not None})
        if path == "/m/push/token" and self.command == "DELETE":
            devices().clear_push_token(did)
            live_activities().forget_device(did)
            return self.send(200, {"ok": True})
        if path == "/m/push/activity" and self.command == "POST":
            fields = bridge_live_activity.valid_registration(d)
            if fields is None:
                return self.send(400, {"error": "Bad Live Activity registration."})
            return self.send(200, {"ok": True, "enabled": live_activities().register(did, *fields)})
        if path == "/m/push/presence" and self.command == "POST":
            following, visible = d.get("following", True), d.get("visible")
            if not isinstance(d.get("away"), bool) or not isinstance(following, bool):
                return self.send(400, {"error": "Say whether the app is away."})
            chat = _push_chat(visible) if visible is not None else None
            if visible is not None and chat is None:
                return self.send(400, {"error": "Name the chat on screen."})
            after = d.get("local_after", -1)
            if type(after) is not int or not -1 <= after < 2**63:
                return self.send(400, {"error": "Bad notification cursor."})
            push = pusher()
            push.presence(did, d["away"], following, chat)
            answer = {"ok": True, "badge": push.badge(), "ttl": bridge_push.FOREGROUND_TTL}
            if "local_after" in d:
                cursor, events = push.local_events(did, None if after == -1 else after)
                config = push.config()
                relay_mode = isinstance(config, bridge_push.relay.RelayConfig)
                enabled = any(r.get("relay") for r in devices().push_targets(did)) if relay_mode else config is not None
                answer.update(local_cursor=cursor, local_events=events, push_enabled=enabled,
                              push_registered=devices().has_push_token(did))
                if chat is not None and not d["away"]:
                    answer["visible_root"] = LINEAGE.root(*chat)
            return self.send(200, answer)
        if path == "/m/push/read" and self.command == "POST":
            chat = _push_chat(d)
            if chat is None:
                return self.send(400, {"error": "Name the chat that was opened."})
            return self.send(200, {"ok": True, "badge": pusher().read(*chat)})
        if path == "/m/push/prefs" and self.command == "GET":
            saved = devices().push_prefs(did)
            return self.send(200, {c: saved.get(c) is not False for c in bridge_push.CATEGORIES})
        if path == "/m/push/prefs" and self.command == "POST":
            if not d or set(d) - set(bridge_push.CATEGORIES) or not all(isinstance(v, bool) for v in d.values()):
                return self.send(400, {"error": "Choose which notifications to get: %s." % ", ".join(bridge_push.CATEGORIES)})
            saved = {**devices().push_prefs(did), **d}
            devices().set_push_prefs(did, saved)
            return self.send(200, {c: saved.get(c) is not False for c in bridge_push.CATEGORIES})
        return self.send(404, {"error": "not found"})

    def session_flags(self):
        d = self.json_body()
        pid, ids, fields = d.get("profile"), d.get("ids"), d.get("fields")
        if not isinstance(pid, str) or pid not in profile_ids():
            return self.send(404, {"error": "unknown bot"})
        if not isinstance(ids, list) or not 1 <= len(ids) <= 200 or any(
                not isinstance(sid, str) or not _WS_SID.fullmatch(sid) for sid in ids):
            return self.send(400, {"error": "Choose up to 200 chats."})
        if (not isinstance(fields, dict) or not fields
                or set(fields) - {"archived", "pinned"}
                or any(not isinstance(value, bool) for value in fields.values())):
            return self.send(400, {"error": "Only archive and pin flags can change."})
        if not key_for(pid):
            return self.send(404, {"error": "unknown or unreachable bot"})
        unique = list(dict.fromkeys(ids))
        # A chat with pinned messages is protected: archiving it needs an explicit confirmation
        # (`confirm_pins: true`) that the person saw how many pins it holds. Pins are kept either way.
        held = {}
        if fields.get("archived") is True and d.get("confirm_pins") is not True:
            store = pin_store()
            held = store.counts(pid, unique) if store is not None else {}
        if held:
            unique = [sid for sid in unique if sid not in held]
            if not unique:
                return self.send(409, {"error": "Those chats have pinned messages.", "code": "has_pins",
                                       "pins": held, "updated": [],
                                       "errors": {sid: "has %d pinned message%s" % (n, "" if n == 1 else "s")
                                                  for sid, n in held.items()}})
        try:
            updated, errors = set_session_flags(pid, unique, fields)
        except Exception as e:
            log("session flags failed: %s: %s" % (type(e).__name__, e))
            return self.send(502, {"error": "Hermes could not update those chats."})
        unreachable = [sid for sid, why in errors.items() if why == UNREACHABLE]
        if unreachable and not updated:
            # Nothing landed because the gateway is down (a restart): a 503 tells the phone to keep these
            # on its own disk and send them again when Hermes answers, instead of showing a refusal.
            return self.send(503, {"error": UNREACHABLE, "unreachable": unreachable, "updated": [], "errors": errors})
        for sid, n in held.items():
            errors[sid] = "has %d pinned message%s" % (n, "" if n == 1 else "s")
        return self.send(200, {"updated": updated, "errors": errors, **({"unreachable": unreachable} if unreachable else {}),
                               **({"pins": held} if held else {})})

    def pins_route(self, path):
        """GET/DELETE /m/pins/<bot>/<chat>, POST it with {message_id}, DELETE /m/pins/<bot>/<chat>/<message id>."""
        m = re.fullmatch(r"/m/pins/([^/]+)/([^/]+)(?:/([0-9]{1,18}))?", path)
        if not m:
            return self.send(404, {"error": "not found"})
        pid, sid, mid = m.group(1), m.group(2), m.group(3)
        if pid not in profile_ids():
            return self.send(404, {"error": "unknown bot"})
        if not _WS_SID.fullmatch(sid):
            return self.send(400, {"error": "Bad chat id."})
        store = pin_store()
        if store is None:
            return self.send(503, {"error": "Pinned messages are unavailable on this Mac.", "code": "unavailable"})
        try:
            if mid is None and self.command == "GET":
                return self.send(200, {"pins": store.list(pid, sid), "limit": bridge_pins.MAX_PINS_PER_CHAT})
            if mid is None and self.command == "POST":
                raw = self.json_body().get("message_id")
                if type(raw) is not int or not 0 < raw < 2**63:
                    return self.send(400, {"error": "Bad message id."})
                pin, created = pin_message(pid, sid, raw)
                return self.send(201 if created else 200, {"pin": pin, "pins": store.list(pid, sid)})
            if mid is None and self.command == "DELETE":
                return self.send(200, {"removed": store.clear(pid, sid), "pins": []})
            if mid is not None and self.command == "DELETE":
                removed = store.remove(pid, sid, int(mid))
                return self.send(200, {"removed": 1 if removed else 0, "pins": store.list(pid, sid)})
            return self.send(405, {"error": "Method not allowed."})
        except bridge_pins.PinError as e:
            return self.send(e.status, {"error": str(e), "code": e.code})
        except sqlite3.Error as e:
            log("pins failed: %s" % type(e).__name__)
            return self.send(503, {"error": "Pinned messages are unavailable right now.", "code": "unavailable"})

    def drafts_route(self, q):
        """The phone's unsent drafts, mirrored. GET ?scope= one draft (404 when none), GET with no scope lists them,
        PUT {scope, text, pastes, attachments, edited} saves one, DELETE ?scope=&before= removes one. Each phone sees
        only its own bucket (see bridge_drafts.bucket)."""
        store = draft_store()
        if store is None:
            return self.send(503, {"error": "Draft backup is unavailable on this Mac.", "code": "unavailable"})
        try:
            owner_bucket = bridge_drafts.bucket(self.device_claims, self.owner_ok(), self.headers.get("X-HM-Install"))
            if self.command == "GET":
                if "scope" not in q:
                    return self.send(200, {"drafts": store.list(owner_bucket)})
                record = store.get(owner_bucket, q["scope"])
                if record is None:
                    return self.send(404, {"error": "No saved draft.", "code": "not_found"})
                return self.send(200, {"draft": record})
            if self.command == "PUT":
                record, stale = store.put(owner_bucket, self.json_body(), device=self.device_claims.get("did"))
                return self.send(200, {"saved": not stale, "stale": stale, "updated": record["updated"],
                                       "edited": record["edited"]})
            if self.command == "DELETE":
                before = q.get("before")
                try:
                    before = float(before) if before is not None else None
                except ValueError:
                    return self.send(400, {"error": "Bad time.", "code": "bad_before"})
                return self.send(200, {"removed": store.delete(owner_bucket, q.get("scope"), before)})
            return self.send(405, {"error": "Method not allowed."})
        except bridge_drafts.DraftError as e:
            return self.send(e.status, {"error": str(e), "code": e.code})
        except OSError as e:
            log("drafts failed: %s" % type(e).__name__)
            return self.send(*failure_reply(e))

    def hermes_project_chats(self, slug):
        """GET: the chats Hermes files under one of its Projects (working directory inside the project's
        folders), newest first, in the chat list's row shape."""
        if self.command != "GET":
            return self.send(405, {"error": "Method not allowed."})
        projects = hermes_projects.load(HERMES)
        project = hermes_projects.find(projects, slug)
        if project is None:
            return self.send(404, {"error": "That project isn't in Hermes anymore."})
        con = _ro("default")
        if con is None:
            return self.send(200, {"data": [], "can_start": False})
        try:
            ids = hermes_projects.session_ids(con, projects, slug)
            rows = []
            if ids:
                sql = "SELECT %s FROM sessions WHERE id IN (%s)" % (_session_cols(con), ",".join("?" for _ in ids))
                found = {r["id"]: r for r in con.execute(sql, ids)}
                for sid in ids:
                    if sid in found:
                        d = _session_flags(found[sid])
                        d["profile"] = "default"
                        rows.append(d)
        except sqlite3.Error as e:
            log("project chats: %s" % type(e).__name__)
            return self.send(503, {"error": "Couldn't read this project's chats."})
        finally:
            con.close()
        page = bridge_pins.with_pin_counts({"data": with_mobile_origins(rows)}, pin_store())
        page["can_start"] = hermes_projects.start_folder(project) is not None
        page["folder"] = os.path.basename(project["primary"]) if project.get("primary") else None
        return self.send(200, page)

    def projects_route(self, u):
        if self.command != "GET":
            return self.send(405, {"error": "Method not allowed."})
        if "?" in self.path or u.query or self.body():
            return self.send(400, {"error": "Bad request."})
        code, body = catalog_response()
        self.send(code, body)

    # ---- projects that make themselves (Build 54) ----
    def auto_local_route(self):
        """The `hm-project` CLI Hermes runs from a chat: loopback only, signed with a key derived from the
        bridge secret (any local process can read that secret, so the signature proves locality, not identity)."""
        if autoprojects is None:
            return self.send(503, {"error": "Auto-projects are unavailable on this Mac.", "code": "unavailable"})
        if self.client_address[0] not in ("127.0.0.1", "::1"):
            return self.send(403, {"error": "This is only for Hermes on this Mac.", "code": "local_only"})
        header = self.headers.get(autoprojects.LOCAL_HEADER)
        ok = header and auto_env().nonces.check(SECRET, header, self.command, self.path, self.body())
        if not ok:
            return self.send(401, {"error": "Bad or reused local signature.", "code": "bad_signature"})
        if self.path == "/m/local/autoprojects/from-chat":
            return self._autoprojects_from_chat(allow_local=True)
        if self.path == "/m/local/autoprojects/refresh":
            d = self.json_body() or {}
            pid = d.get("project")
            if not isinstance(pid, str) or not _WS_ID.match(pid):
                return self._err(400, "Bad project.", "bad_request")
            env = auto_env()
            return self.send(202, autoprojects_start("refresh", lambda stage: autoprojects.refresh_project(env, pid, stage)))
        if self.path == "/m/local/autoprojects/detect":
            d = self.json_body() or {}
            report = autoprojects.detect(auto_env(), dry_run=d.get("dry_run") is not False,
                                         force=d.get("force") is True)
            return self.send(200, report)
        m = re.fullmatch(r"/m/local/autoprojects/jobs/([A-Za-z0-9_-]{1,64})", self.path)
        if m:
            job = autoprojects_jobs().view(m.group(1))
            return self.send(200, job) if job else self.send(404, {"error": "Not found."})
        return self.send(404, {"error": "Not found."})

    def autoprojects_route(self, path, q):
        if autoprojects is None:
            return self.send(503, {"error": "Auto-projects are unavailable on this Mac.", "code": "unavailable"})
        if path == "/m/autoprojects/from-chat":
            if self.command != "POST":
                return self.send(405, {"error": "Method not allowed."})
            return self._autoprojects_from_chat()
        m = re.fullmatch(r"/m/autoprojects/jobs/([A-Za-z0-9_-]{1,64})", path)
        if m:
            if self.command != "GET":
                return self.send(405, {"error": "Method not allowed."})
            job = autoprojects_jobs().view(m.group(1))
            return self.send(200, job) if job else self.send(404, {"error": "Not found."})
        m = re.fullmatch(r"/m/autoprojects/([a-z0-9][a-z0-9_-]{0,63})", path)
        if not m:
            return self.send(404, {"error": "Not found."})
        pid = m.group(1)
        if self.command == "GET":
            meta = manage_overlay().meta(pid)
            return self.send(200, meta) if meta else self.send(404, {"error": "Not found."})
        if self.command == "POST":
            if not self.owner_ok():
                return self._err(403, "Sign in as the owner to keep or dismiss.", "owner_required")
            action = (self.json_body() or {}).get("action")
            if action not in ("keep", "dismiss"):
                return self._err(400, "Action must be keep or dismiss.", "bad_request")
            try:
                done = (manage_overlay().keep_project(pid) if action == "keep"
                        else manage_overlay().dismiss_project(pid))
            except bridge_manage.ManageError as e:
                return self._err(e.status, str(e), e.code)
            if not done:
                return self._err(404, "No spotted project matches.", "not_found")
            return self.send(200, {"ok": True, "id": pid, "action": action})
        return self.send(405, {"error": "Method not allowed."})

    def _autoprojects_from_chat(self, allow_local=False):
        """Make the project for one chat because he asked. Returns the job the phone (or CLI) then polls."""
        try:
            d = self.json_body()
            profile, sid = d.get("profile"), d.get("session_id")
            if profile not in profile_ids() or not isinstance(sid, str):
                return self._err(400, "Bad chat.", "bad_request")
            if not _WS_SID.fullmatch(sid):
                return self._err(400, "Bad chat.", "bad_request")
            if profile_protected(profile, explicit=allow_local):
                return self._err(403, "This bot stays off the projects tab.", "not_eligible")
            if not (profile == "default" or profile in autoprojects_profiles()):
                return self._err(403, "This bot isn't set up for projects on the Mac.", "not_eligible")
            rules = d.get("rules") if allow_local else None  # the CLI's --rules: rules he stated for this project
            if rules is not None and (not isinstance(rules, str) or len(rules.encode("utf-8")) > 4096):
                return self._err(400, "Bad rules.", "bad_request")
            env = auto_env()
            job = autoprojects_start("chat", lambda stage: autoprojects.from_chat(env, profile, sid, stage, rules=rules or ""))
            return self.send(202, job)
        except autoprojects.AutoError as e:
            return self._err(e.status, str(e), e.code)
        except Exception as e:  # noqa: BLE001
            log("autoprojects from-chat failed: %s" % type(e).__name__)
            return self._err(502, "Making the project failed on your Mac.", "failed")

    # ---- owner management (slice B): every route needs owner_ok; PIN routes share one limiter ----
    def _err(self, status, message, code, **extra):
        return self.send(status, dict({"error": message, "code": code}, **extra))

    def _pin_gate(self):
        """True when the PIN in the JSON body is right. Otherwise answers and returns False; only the
        attempt counter can change. The PIN is read from the body field `pin` and nowhere else."""
        try:
            bridge_owner.check_pin(owner_dir(), self.json_body().get("pin"))
            return True
        except bridge_owner.OwnerError as e:
            msg = {"pin_locked": "Too many wrong PINs. Try again later.", "pin_unset": "No deletion PIN is set.",
                   "pin_required": "Enter your PIN.", "pin_wrong": "Wrong PIN."}[e.code]
            self._err(e.status, msg, e.code, **({"retry_after": e.retry_after} if e.retry_after else {}))
            return False

    def manage_pin(self):
        """Owner-only deletion PIN: GET -> {configured}; POST {pin, confirm, current?} sets it the first time
        (no verifier on disk) or changes it (current PIN checked by the shared limiter). Nothing secret is
        ever returned; the reply is only {ok, configured}."""
        if self.command == "GET":
            return self.send(200, {"configured": bridge_owner.verifier_state(owner_dir()) == "ok"})
        if self.command != "POST":
            return self.send(405, {"error": "Method not allowed."})
        d = self.json_body()
        new, again = d.get("pin"), d.get("confirm")
        if not (isinstance(new, str) and isinstance(again, str) and hmac.compare_digest(new.encode(), again.encode())):
            return self._err(400, "The two PINs don't match.", "pin_mismatch")
        try:
            bridge_owner.change_pin(owner_dir(), new, d.get("current"))
        except bridge_owner.OwnerError as e:
            msg = {"pin_locked": "Too many wrong PINs. Try again later.", "pin_unset": "The PIN file on the Mac is damaged.",
                   "pin_required": "Enter your current PIN.", "pin_wrong": "Wrong PIN.",
                   "pin_invalid": "The PIN must be exactly 4 digits."}[e.code]
            return self._err(e.status, msg, e.code, **({"retry_after": e.retry_after} if e.retry_after else {}))
        log("owner deletion PIN %s" % ("changed" if d.get("current") is not None else "set"))
        return self.send(200, {"ok": True, "configured": True})

    def manage_route(self, path, q=None):
        if not self.owner_ok():
            return self._err(403, "Sign in as the owner to manage this.", "owner_required")
        try:
            m = manage_overlay()
            parts = path.split("/")[3:]  # after /m/manage
            method = self.command
            if parts == ["pin"]:
                return self.manage_pin()
            if parts == ["archived"]:
                if method != "GET":
                    return self.send(405, {"error": "Method not allowed."})
                return self.send(200, self.manage_archived(m))
            if parts == ["bots"]:
                if method == "GET":
                    return self.send(200, {"personas": m.personas(), "hosts": persona_hosts(),
                                           "manageable": manageable_bots()})
                if method != "POST":
                    return self.send(405, {"error": "Method not allowed."})
                d = self.json_body()
                hosts = persona_hosts()
                if not hosts:
                    return self._err(403, "No bot can host app bots.", "no_host")
                if d.get("host") not in hosts:
                    return self._err(403, "That bot can't host app bots.", "bad_host")
                return self.send(201, m.create_persona(d.get("name"), d.get("persona"), d["host"]))
            if parts == ["projects"]:
                if method != "POST":
                    return self.send(405, {"error": "Method not allowed."})
                d = self.json_body()
                code, body = bridge_projects.catalog_response()
                if code != 200:
                    return self._err(503, "Project catalog unavailable.", "unavailable")
                ids = {p["id"] for p in json.loads(body).get("projects") or []}
                return self.send(201, m.create_project(d.get("title"), d.get("summary"), d.get("id"), ids))
            if len(parts) >= 2 and parts[0] == "projects" and bridge_projects.ID_RE.fullmatch(parts[1]):
                return self.manage_project(m, parts[1], parts[2:])
            if bridge_identity.ROUTE.match(path):
                return self.manage_bot(m, parts[1], parts[2:])
            if len(parts) >= 2 and parts[0] == "bots" and re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,63}", parts[1]):
                return self.manage_bot(m, parts[1], parts[2:])
            return self.send(404, {"error": "not found"})
        except bridge_manage.ManageError as e:
            return self._err(e.status, str(e), e.code)
        except Exception as e:  # type only: never a PIN, body or path
            log("manage route failed: %s" % type(e).__name__)
            return self._err(502, "Management request failed.", "failed")

    def manage_archived(self, m):
        code, body = bridge_projects.catalog_response()
        titles = {p["id"]: p.get("title") for p in (json.loads(body).get("projects") or [])} if code == 200 else {}
        managed = {p["id"]: p["title"] for p in m.managed_projects()}
        projects = [{"id": i, "title": managed.get(i) or titles.get(i) or i, "managed": i in managed}
                    for i in sorted(m.archived_projects()) if i in managed or i in titles]
        names = {b["id"]: b["name"] for b in bots()}
        live = [{"id": i, "name": i.replace("-", " ").replace("_", " ").title(), "managed": False}
                for i in sorted(m.archived_bots()) if i in profile_ids()]
        return {"projects": projects, "bots": live + m.personas(archived=True)}

    def manage_project(self, m, pid, rest):
        method = self.command
        if rest == [] and method == "PATCH":
            d = self.json_body()
            if pid not in m.managed_ids():
                code, body = bridge_projects.catalog_response()
                known = code == 200 and any(p["id"] == pid for p in json.loads(body).get("projects") or [])
                return self._err(403, "This project is read-only.", "read_only") if known \
                    else self._err(404, "Not found.", "not_found")
            return self.send(200, m.update_project(pid, d))
        if rest == ["archive"] and method == "POST":
            if not self._pin_gate():
                return
            if pid not in {p["id"] for p in json.loads(catalog_response()[1]).get("projects") or []}:
                return self._err(404, "Not found.", "not_found")
            m.archive_project(pid)
            return self.send(200, {"ok": True, "id": pid, "archived": True})
        if rest == ["restore"] and method == "POST":
            if not m.restore_project(pid):
                return self._err(404, "Not found.", "not_found")
            return self.send(200, {"ok": True, "id": pid, "archived": False})
        return self.send(405 if rest in ([], ["archive"], ["restore"]) else 404, {"error": "not found"})

    def manage_bot(self, m, bid, rest):
        method = self.command
        if rest[:1] == ["identity"]:
            return self.manage_identity(bid, rest[1:])
        if rest == ["chats"] and method == "POST":
            persona = m.persona(bid)
            if not persona or persona["archived"]:
                return self._err(404, "Not found.", "not_found")
            host = persona["host"]
            if host not in persona_hosts():
                return self._err(403, "No bot can host this app bot.", "no_host")
            if turns is None:
                return self._err(503, "Turn engine unavailable.", "unavailable")
            title = self.json_body().get("title")
            if title is not None and not isinstance(title, str):
                return self._err(400, "Bad title.", "bad_request")
            try:
                created = turns.create_session(profile_home(host), host)
            except turns.TurnError:
                return self._err(502, "Hermes couldn't create this chat.", "failed")
            stored = created.get("stored_session_id")
            if not isinstance(stored, str) or not _WS_SID.match(stored):
                return self._err(502, "Hermes didn't return a canonical chat id.", "failed")
            title = (title or "").strip()[:120] or "New chat"
            m.link_chat(host, stored, bid, title)
            return self.send(201, {"profile": host, "session_id": stored, "title": title, "persona_id": bid})
        if rest == ["archive"] and method == "POST":
            if not self._pin_gate():
                return
            if bridge_manage.PERSONA_ID_RE.fullmatch(bid):
                if not m.set_persona_archived(bid, True):
                    return self._err(404, "Not found.", "not_found")
            elif bid in manageable_bots() and bid not in m.archived_bots():
                m.archive_bot(bid)
            else:
                return self._err(403, "This bot can't be archived here.", "not_manageable")
            return self.send(200, {"ok": True, "id": bid, "archived": True})
        if rest == ["restore"] and method == "POST":
            if bridge_manage.PERSONA_ID_RE.fullmatch(bid):
                ok = m.set_persona_archived(bid, False)
            else:
                ok = m.restore_bot(bid)
            if not ok:
                return self._err(404, "Not found.", "not_found")
            return self.send(200, {"ok": True, "id": bid, "archived": False})
        return self.send(405 if rest in (["chats"], ["archive"], ["restore"]) else 404, {"error": "not found"})

    def manage_identity(self, bid, rest):
        try:
            if bid not in profile_ids():
                return self._err(404, "That bot was not found.", "not_found")
            if profile_protected(bid, explicit=True):
                return self._err(403, "This bot is not available for identity editing.", "not_allowed")
            identity = bridge_identity.Identity(bid, profile_home(bid), STATE_DIR)
            match self.command, rest:
                case "GET", []:
                    doc = identity.read()
                case "PUT", ["personality"]:
                    body = self.json_body()
                    doc = identity.personality(body.get("text"), body.get("revision"))
                case "POST", [section, "undo"] if section in bridge_identity.SECTIONS:
                    doc = identity.undo(section)
                case "POST", [section, "entries"] if section in bridge_identity.MEMORIES:
                    doc = identity.entry(section, "add", text=self.json_body().get("text"))
                case ("PUT" | "DELETE"), [section, "entries", entry_id] if section in bridge_identity.MEMORIES:
                    if self.command == "PUT":
                        doc = identity.entry(section, "replace", entry_id, self.json_body().get("text"))
                    else:
                        doc = identity.entry(section, "remove", entry_id)
                case _:
                    return self._err(404, "That identity route was not found.", "not_found")
        except bridge_identity.IdentityError as exc:
            return self._err(exc.status, str(exc), exc.code, **exc.details)
        except Exception as exc:
            log("Bot identity request failed: %s" % type(exc).__name__)
            return self._err(500, "The bridge could not access this bot's identity.", "failed")
        return self.send(200, doc)

    # ---- Projects workspaces (single owner; every route sits behind the bearer check in route()) ----
    def workspace_route(self, path, q=None):
        q = q or {}
        try:
            grants = workspace_grants()
            owner = workspace_owner_mode()
            catalog = workspace_catalog() if owner else {}
            if path == "/m/workspaces":
                if self.command != "GET":
                    return self.send(405, {"error": "Method not allowed."})
                active = sorted(set().union(*grants.values()))
                if not owner:  # build-4 shape exactly
                    return self.send(200, {"projects": sorted(grants), "profiles": active})
                base = workspace_base_eligible()
                return self.send(200, {"projects": sorted(catalog), "profiles": active, "mode": "owner",
                                       "workspaces": [{"id": p, "assigned": sorted(grants.get(p, ())),
                                                       "eligible": workspace_eligible(p, catalog, base)}
                                                      for p in sorted(catalog)]})
            m = re.match(r"^/m/workspace-artifacts/([^/]+)(?:/([^/]+))?$", path)
            if m:
                if self.command != "GET":
                    return self.send(405, {"error": "Method not allowed."})
                profile, sid = m.group(1), m.group(2)
                if not (profile == "default" or PROFILE_RE.match(profile)) or (sid and not _WS_SID.match(sid)):
                    return self.send(404, {"error": "Not found."})
                if set(q) - {"project"}:
                    return self.send(400, {"error": "Bad request."})
                project = q.get("project")
                if sid:
                    # One chat's files: the chat must be linked to a project this bot is currently granted.
                    linked = workspace_store().project_for(profile, sid) if grants else None
                    if linked is None or profile not in grants.get(linked, ()) or project not in (None, linked):
                        return self.send(200, {"artifacts": []})
                    project = linked
                else:
                    # Bot library: always one explicit, currently enabled project. Never cross-project.
                    if not isinstance(project, str) or not _WS_ID.match(project):
                        return self.send(400, {"error": "A project is required."})
                    if profile not in grants.get(project, ()):
                        return self.send(200, {"artifacts": []})
                rows = workspace_store().list_artifacts(profile, sid, project)
                return self.send(200, {"artifacts": [r for r in rows if r.get("project_id") == project
                                                     and r.get("profile") in grants.get(project, ())]})
            m = re.match(r"^/m/workspace-file/([A-Za-z0-9_-]{1,80})$", path)
            if m:
                if self.command != "GET":
                    return self.send(405, {"error": "Method not allowed."})
                if not grants:
                    return self.send(404, {"error": "Not found."})
                row, data = workspace_store().read_artifact(m.group(1))
                if row.get("profile") not in grants.get(row.get("project_id"), ()):
                    return self.send(404, {"error": "Not found."})
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(len(data)))
                self.send_header("Content-Disposition", content_disposition(row.get("name")))
                self.send_header("Cache-Control", "no-store")
                self.send_header("X-Content-Type-Options", "nosniff")
                self.end_headers()
                if self.command != "HEAD":
                    self.wfile.write(data)
                return
            m = re.match(r"^/m/workspaces/([^/]+)(?:/(instructions|rules|files|chats|assignment)(?:/([^/]+))?)?$", path)
            if not m or not _WS_ID.match(m.group(1)):
                return self.send(404, {"error": "Not found."})
            project, part, item = m.groups()
            if part == "assignment" and not owner and self.command == "PUT":
                return self.send(403, {"error": "Assignments are managed by the operator.", "code": "operator_managed"})
            # Owner-managed workspaces: every mutation needs the owner scope. Operator mode keeps build-4
            # compatibility for existing password/local tokens. A paired phone never gains owner scope.
            paired = self.device_claims.get("method") == "pair"
            if (owner or paired) and self.command in ("PUT", "POST", "DELETE", "PATCH") and part != "chats" and not self.owner_ok():
                return self.send(403, {"error": "Owner sign-in required.", "code": "owner_required"})
            if owner:  # every valid catalog project has a workspace, with or without active bots
                if project not in catalog:
                    return self.send(404, {"error": "Not found."})
                allowed = grants.get(project, set())
            else:
                allowed = grants.get(project)
                if not allowed:
                    return self.send(404, {"error": "Not found."})
            store = workspace_store()
            if part is None and not item:
                if self.command != "GET":
                    return self.send(405, {"error": "Method not allowed."})
                return self.send(200, self.workspace_detail(store, project, allowed, owner, catalog))
            if part == "assignment" and not item:
                if self.command != "PUT":
                    return self.send(405, {"error": "Method not allowed."})
                d = self.json_body()
                profiles, revision = d.get("profiles"), d.get("revision")
                if (not isinstance(profiles, list) or len(profiles) > 32 or any(not isinstance(b, str) for b in profiles)
                        or isinstance(revision, bool) or not isinstance(revision, int) or revision < 0):
                    return self.send(400, {"error": "Bad assignment."})
                workspace_seed(store)
                try:
                    store.set_assignment(project, profiles, revision, workspace_eligible(project, catalog))
                except WorkspaceError as e:
                    if e.kind == "stale":
                        view = self.workspace_assignment(store, project, owner, catalog, allowed=None)
                        return self.send(409, {"error": str(e), "code": "stale", "assignment": view})
                    raise
                return self.send(200, {"assignment": self.workspace_assignment(store, project, owner, catalog)})
            if part in ("instructions", "rules") and not item:
                if self.command != "PUT":
                    return self.send(405, {"error": "Method not allowed."})
                if part == "rules" and not hasattr(store, "save_rules"):
                    return self.send(404, {"error": "Not found."})
                body = self.json_body()
                value = body.get(part)
                if not isinstance(value, str):
                    return self.send(400, {"error": "%s must be text." % part.capitalize()})
                save = store.save_rules if part == "rules" else store.save_instructions
                if body.get("revision") is None:
                    save(project, value)
                else:
                    if not isinstance(body["revision"], str):
                        return self.send(400, {"error": "Bad revision."})
                    save(project, value, body["revision"])
                out = {"ok": True}
                if owner or body.get("revision") is not None or part == "rules":  # operator mode, no revision: build-4 reply
                    out["revision"] = hashlib.sha256(value.encode("utf-8")).hexdigest()
                return self.send(200, out)
            if part == "files" and not item and self.command == "POST":
                d = self.json_body()
                name = safe_name(d.get("name"))
                if not name or not isinstance(d.get("data"), str):
                    return self.send(400, {"error": "A file name and data are required."})
                row = store.add_file(project, name, d["data"])
                if "sha" not in row and hasattr(store, "get_file"):
                    row = dict(row, sha=store.get_file(project, row["id"])["sha"])
                return self.send(201, row)
            if part == "files" and item and self.command == "GET":
                return self.send(200, store.get_file(project, item))
            if part == "files" and item and self.command == "PUT":
                d = self.json_body()
                return self.send(200, store.put_file(project, item, d.get("content"), d.get("sha")))
            if part == "files" and item and self.command == "DELETE":
                if not _WS_FILE_ID.match(item):
                    return self.send(404, {"error": "Not found."})
                store.delete_file(project, item)
                return self.send(200, {"ok": True})
            if part == "chats" and not item and self.command == "POST":
                return self.workspace_new_chat(store, project, allowed)
            if part == "chats" and not item and self.command == "DELETE":
                # Take a chat out of this project (Build 59: undo for one Hermes linked by mistake). Owner only;
                # Hermes never links it to this project again.
                if not self.owner_ok() and (owner or paired):
                    return self.send(403, {"error": "Owner sign-in required.", "code": "owner_required"})
                d = self.json_body()
                profile, sid = d.get("profile"), d.get("session_id")
                if (not isinstance(profile, str) or not (profile == "default" or PROFILE_RE.match(profile))
                        or not isinstance(sid, str) or not _WS_SID.match(sid) or not hasattr(store, "unlink_chat")):
                    return self.send(400, {"error": "Bad chat."})
                if not store.unlink_chat(project, profile, sid):
                    return self.send(404, {"error": "That chat isn't in this project."})
                try:
                    manage_overlay().add_unlinked(project, (profile, sid))
                except Exception as e:  # noqa: BLE001  (the unlink stands; only the memory of it failed)
                    log("workspace unlink memory failed: %s" % type(e).__name__)
                return self.send(200, {"ok": True})
            return self.send(405 if part else 404, {"error": "Method not allowed."})
        except WorkspaceError as e:
            body = {"error": str(e)}
            if getattr(e, "kind", None):
                body.update(e.extra, code=e.kind)
            return self.send(e.code, body)
        except Exception as e:  # type only: never a path, token, prompt or body
            log("workspace route failed: %s" % type(e).__name__)
            return self.send(502, {"error": "Projects request failed."})

    def workspace_assignment(self, store, project, owner, catalog, allowed=None):
        """The `assignment` object of the wire contract for one project."""
        if not owner:
            allow = workspace_allowlist().get(project, frozenset())
            now = sorted((workspace_grants().get(project) or set()))
            return {"editable": False, "revision": 0, "assigned": now, "inactive": sorted(set(allow) - set(now)),
                    "eligible": now}
        revision, stored = store.assignment(project)
        eligible = workspace_eligible(project, catalog)
        return {"editable": self.owner_ok(), "revision": revision, "assigned": [b for b in stored if b in eligible],
                "inactive": [b for b in stored if b not in eligible], "eligible": eligible}

    def workspace_detail(self, store, project, allowed, owner, catalog):
        d = dict(store.detail(project))
        chats = d.get("chats") or []
        d["chats"] = [c for c in chats if c.get("profile") in allowed]
        d["hidden_chats"] = len(chats) - len(d["chats"])
        d["artifacts"] = [a for a in d.get("artifacts") or [] if a.get("profile") in allowed]
        d["profiles"] = sorted(allowed)
        d["mode"] = "owner" if owner else "operator"
        d["instructions_revision"] = hashlib.sha256((d.get("instructions") or "").encode("utf-8")).hexdigest()
        if "rules" in d:
            d["rules_revision"] = hashlib.sha256((d.get("rules") or "").encode("utf-8")).hexdigest()
        files = store.files_with_sha(project) if hasattr(store, "files_with_sha") else d.get("files") or []
        editable = self.owner_ok() if owner else self.device_claims.get("method") != "pair"
        d["editable"] = editable
        d["files"] = [dict(f, editable=editable) for f in files]
        d["assignment"] = self.workspace_assignment(store, project, owner, catalog)
        return d

    def workspace_new_chat(self, store, project, allowed):
        if turns is None:
            return self.send(503, {"error": "Turn engine unavailable."})
        d = self.json_body()
        profile, title = d.get("profile"), d.get("title")
        if not isinstance(profile, str) or profile not in allowed:
            return self.send(403, {"error": "That bot isn't enabled for this project."})
        if title is not None and not isinstance(title, str):
            return self.send(400, {"error": "Bad title."})
        try:
            # A titled upstream create can resume an existing chat by name. Mint an
            # untitled chat; the requested display title belongs to workspace metadata.
            created = turns.create_session(profile_home(profile), profile)
        except turns.TurnError as e:
            return self.send(e.code, {"error": "Hermes couldn't create this project chat."})
        stored = created.get("stored_session_id")  # the canonical id; never a client-supplied one
        if not isinstance(stored, str) or not _WS_SID.match(stored):
            return self.send(502, {"error": "Hermes didn't return a canonical chat id."})
        return self.send(201, store.link_chat(project, profile, stored, (title or "").strip()[:120] or "New chat"))

    def skill_route(self):
        """Create a skill file, or append a note to one this bot already has, then rescan."""
        if turns is None:
            return self.send(503, {"error": "Turn engine unavailable: %s" % TURNS_ERROR})
        d = self.json_body()
        pid = str(d.get("profile") or "")
        if pid not in profile_ids():
            return self.send(404, {"error": "unknown bot"})
        home = profile_home(pid)
        action = d.get("action")
        try:
            if action == "create":
                saved = transcript.create_skill(home, str(d.get("name") or ""), str(d.get("description") or ""),
                                                str(d.get("body") or ""))
            elif action == "append":
                saved = transcript.append_skill(home, str(d.get("name") or ""), str(d.get("note") or ""))
            else:
                return self.send(400, {"error": "Say whether to create a skill or append a note."})
        except ValueError as e:
            return self.send(400, {"error": str(e)})
        except OSError:
            return self.send(500, {"error": "Could not write that skill."})
        reloaded = False
        try:
            turns.reload_skills(home, pid)
            reloaded = True
        except Exception:
            log("skill reload failed")
        return self.send(200, {**saved, "reloaded": reloaded, "skills": transcript.skill_names(home)})

    # ---- chats through the gateway's canonical session protocol (the desktop app's) ----
    def chat_route(self, path, q):
        if turns is None:
            return self.send(503, {"error": "Turn engine unavailable: %s" % TURNS_ERROR})
        try:
            match = re.fullmatch(r"/m/chat/([^/]+)/([^/]+)/activity", path)
            if match and self.command == "GET":
                pid, sid = match.groups()
                seq = q.get("after", "0")
                if pid not in profile_ids() or not re.fullmatch(r"[0-9]{1,16}", seq):
                    return self.send(400, {"error": "Invalid activity request."})
                try:
                    page = turns.run(turns.session_activity(profile_home(pid), sid, q.get("epoch"), int(seq)),
                                     timeout=5, cancel=True)
                except TimeoutError:
                    return self.send(504, {"error": "Session activity timed out."})
                return self.send(200, page)
            if path == "/m/turns" and self.command == "GET":
                return self.send(200, {"turns": turns.live_turns()})
            m = re.match(r"^/m/turns/(turn_[0-9a-f]{32})(/events|/stop|/approval|/clarify|/queue|/queue-with-runtime|/steer)?$", path)
            if m:
                turn = turns.get_turn(m.group(1))
                if turn is None and self.command == "GET":
                    turn = turns.completed_primary(m.group(1), admissions_dir(), profile_home)
                if turn is None:
                    return self.send(404, {"error": "That reply is no longer running."})
                action = m.group(2) or ""
                if action == "/events" and self.command == "GET":
                    last = self.headers.get("Last-Event-ID") or q.get("after")
                    return self.tail(turn, int(last) + 1 if last not in (None, "") and str(last).lstrip("-").isdigit() else 0)
                if action in ("/queue", "/queue-with-runtime", "/steer") and self.command == "POST":
                    body = self.json_body()
                    mode = "steer" if action == "/steer" else "queue"
                    return self.send(200, turns.follow_up(turn, mode, body.get("text"), body.get("submission_id"), body,
                                                          body.get("attachments")))
                if action == "/stop" and self.command == "POST":
                    turns.stop(turn)
                    return self.send(200, {"ok": True})
                if action == "/clarify" and self.command == "POST":
                    d = self.json_body()
                    turns.answer_clarify(turn, d.get("answer"), d.get("request_id"), d.get("execution_generation"))
                    return self.send(200, {"ok": True})
                if action == "/approval" and self.command == "POST":
                    d = self.json_body()
                    turns.approve(turn, str(d.get("choice") or "deny"), d.get("request_id"), d.get("execution_generation"))
                    return self.send(200, {"ok": True})
                if not action and self.command == "GET":
                    return self.send(200, turn.summary())
                return self.send(405, {"error": "method not allowed"})
            branching = re.fullmatch(r"/m/chat/([^/]+)/([^/]+)/branch", path)
            if branching:
                if self.command != "POST":
                    return self.send(405, {"error": "method not allowed"})
                pid, sid = branching.groups()
                if pid not in profile_ids():
                    return self.send(404, {"error": "unknown bot"})
                if not _WS_SID.fullmatch(sid):
                    return self.send(400, {"error": "Bad chat id."})
                body = self.json_body()
                return self.send(200, turns.branch(profile_home(pid), sid, body.get("message_id"), body.get("title")))
            found = re.fullmatch(r"/m/chat/([^/]+)/([^/]+)/search", path)
            if found:
                if self.command != "GET":
                    return self.send(405, {"error": "method not allowed"})
                pid, sid = found.groups()
                if pid not in profile_ids():
                    return self.send(404, {"error": "unknown bot"})
                if not _WS_SID.fullmatch(sid):
                    return self.send(400, {"error": "Bad chat id."})
                query = (q.get("q") or "").strip()
                return self.send(200, search_chat(pid, sid, query))
            preview = re.fullmatch(r"/m/chat/([^/]+)/([^/]+)/media/([0-9a-f]{64})", path)
            by_path = re.fullmatch(r"/m/chat/([^/]+)/([^/]+)/file", path)
            if preview or by_path:
                if self.command not in ("GET", "HEAD"):
                    return self.send(405, {"error": "method not allowed"})
                pid, sid = (preview or by_path).groups()[:2]
                if pid not in profile_ids():
                    return self.send(404, {"error": "unknown bot"})
                with closing(_session_body_rows(pid, sid, all_pages=True)) as bodies:
                    roots, reply_roots = user_media_roots(), assistant_media_roots()
                    if by_path:
                        found = transcript.file_for_path(bodies, q.get("path") or "", roots, reply_roots)
                    else:
                        found = transcript.file_for_digest(bodies, preview.group(3), roots, reply_roots)
                if found is None:
                    return self.send(404, {"error": "That file is not in this chat."})
                if preview and self.headers.get("X-Hermes-Preview") == "tile-v1" and not self.headers.get("Range"):
                    tile = bridge_tiles.preview(found)
                    if tile is not None:
                        data, mime, tag = tile
                        if self.headers.get("If-None-Match") == tag:
                            return self.send(304, ctype=mime, validator=tag)
                        return self.send(200, data, ctype=mime, validator=tag)
                ctype = transcript._mime(found)
                if ctype.startswith("text/") or found.suffix.lower() in (".svg", ".xml"):
                    ctype = "text/plain; charset=utf-8"  # the phone previews files, it never renders them as pages
                return self._send_ranged(found, ctype)
            queue = re.fullmatch(r"/m/chat/([^/]+)/([^/]+)/queue(?:/([A-Za-z0-9_.:-]{1,128})/(edit|cancel|steer|resolve))?", path)
            if queue:
                pid, sid, admission, action = queue.groups()
                if pid not in profile_ids():
                    return self.send(404, {"error": "unknown bot"})
                if not admission and self.command == "GET":
                    return self.send(200, turns.queue_state(profile_home(pid), sid))
                if admission and self.command == "POST":
                    d = self.json_body()
                    return self.send(200, turns.queue_action(profile_home(pid), pid, sid, admission, action,
                                                             d.get("text"), d.get("submission_id")))
                return self.send(405, {"error": "method not allowed"})
            if path == "/m/uploads" and self.command == "POST":
                d = self.json_body()
                return self.send(200, bridge_uploads.create(uploads_dir(), str(d.get("upload_id") or ""), d.get("filename"),
                                                             d.get("mime"), d.get("size"), d.get("sha256"),
                                                             turns.bridge_media.valid_name, turns.bridge_media.valid_mime))
            up = re.fullmatch(r"/m/uploads/([0-9a-fA-F-]{32,36})", path)
            if up:
                if self.command == "GET":
                    return self.send(200, bridge_uploads.status(uploads_dir(), up.group(1)))
                if self.command == "PATCH":
                    try:
                        offset = int(self.headers.get("Upload-Offset") or "-1")
                    except ValueError:
                        offset = -1
                    return self.send(200, bridge_uploads.append(uploads_dir(), up.group(1), offset, self._body or b""))
                return self.send(405, {"error": "method not allowed"})
            titled = re.fullmatch(r"/m/chat/([^/]+)/([^/]+)/title-suggestion", path)
            if titled and self.command == "POST":
                pid, sid = titled.groups()
                if pid not in profile_ids():
                    return self.send(404, {"error": "unknown bot"})
                title = bridge_titles.suggest(profile_home(pid), session_bodies(pid, sid))
                if not title:
                    return self.send(503, {"error": "Couldn't come up with a title right now. Type one instead."})
                return self.send(200, {"title": title})
            slash = re.fullmatch(r"/m/chat/([^/]+)/([^/]+)/slash", path)
            if slash and self.command == "POST":
                pid, sid = slash.groups()
                if pid not in profile_ids():
                    return self.send(404, {"error": "unknown bot"})
                command = str(self.json_body().get("command") or "").strip()
                result = turns.run_slash(profile_home(pid), sid, command)
                return self.send(200, transcript.public_slash(result))
            context = re.fullmatch(r"/m/chat/([^/]+)/([^/]+)/context(/compact)?", path)
            if context:
                pid, sid, compacting = context.groups()
                if pid not in profile_ids():
                    return self.send(404, {"error": "unknown bot"})
                if not _WS_SID.fullmatch(sid):
                    return self.send(400, {"error": "Bad chat id."})
                if compacting and self.command == "POST":
                    return self.send(*bridge_context.compact(pid, profile_home(pid), sid))
                if not compacting and self.command == "GET":
                    # Never waits: a cached reading, or 202 while one is computed off this thread.
                    return self.send(*bridge_context.breakdown(pid, profile_home(pid), sid, refresh=q.get("refresh") == "1"))
                return self.send(405, {"error": "method not allowed"})
            media = re.fullmatch(r"/m/chat/([^/]+)/media-capabilities", path)
            if media and self.command == "GET":
                pid = media.group(1)
                if pid not in profile_ids():
                    return self.send(404, {"error": "unknown bot"})
                return self.send(200, {"images": image_attachments_supported(),
                                       "files": True,
                                       "video": turns.bridge_media.video_supported(profile_home(pid)),
                                       "max_video_bytes": turns.bridge_media.MAX_BYTES,
                                       "max_file_bytes": turns.bridge_media.MAX_BYTES,
                                       # Big files go through resumable uploads (bridge_uploads), up to this each.
                                       "max_upload_bytes": bridge_uploads.MAX_BYTES,
                                       # Hermes's cap on all media in one message: the phone sizes photo batches to fit.
                                       "max_message_bytes": turns.bridge_media.message_limit(),
                                       # Photos and files arrive as their original type (HEIC stays HEIC); the Mac
                                       # makes a JPEG copy only for the model to look at.
                                       "original_images": True,
                                       "video_files": True,
                                       # Video and audio get a digest on this computer (transcript, key frames,
                                       # screen text), so every model can work with them whatever its inputs.
                                       "media_digest": turns.digests_enabled(),
                                       # Hermes's native image limit per message; the phone splits bigger batches.
                                       "native_images": turns.bridge_media.native_image_limit()})
            m = re.match(r"^/m/chat/([^/]+)/(new|[^/]+/(?:send|send-once|send-receipt|runtime|schedule|scheduled|unschedule))$", path)
            if not m or self.command != "POST":
                return self.send(404, {"error": "not found"})
            pid = m.group(1)
            if pid not in profile_ids():
                return self.send(404, {"error": "unknown bot"})
            home = profile_home(pid)
            received = time.monotonic()  # request_received for a voice turn's latency row
            d = self.json_body()
            if m.group(2) == "new":
                cwd = None
                if d.get("project") is not None:
                    # A Hermes project: the chat starts in that project's folder, which the Mac resolves.
                    # The phone only names the project; it never sends a path.
                    project = hermes_projects.find(hermes_projects.load(HERMES), d.get("project"))
                    if project is None:
                        return self.send(404, {"error": "That project isn't in Hermes anymore.", "code": "no_project"})
                    cwd = hermes_projects.start_folder(project)
                    if cwd is None:
                        return self.send(409, {"error": "This project's folder isn't on the Mac anymore. Fix it in the "
                                                        "Hermes desktop app's Projects.", "code": "no_folder"})
                created = turns.create_session(home, pid, d.get("title"), d.get("request_id"), cwd=cwd)
                # A titled create can reopen an existing desktop chat by name.
                # Only an untitled create through the mobile endpoint proves origin.
                if not d.get("title") and created.get("session_id"):
                    try:
                        journal = turns.primary_journal(admissions_dir())
                        # Inbox rows carry the stored id, which differs once Hermes resumes a lineage.
                        for sid in {created["session_id"], created.get("stored_session_id") or created["session_id"]}:
                            journal.record_mobile_origin(pid, sid)
                    except (OSError, sqlite3.Error) as exc:
                        log("Could not record mobile origin: %s" % type(exc).__name__)
                return self.send(201, created)
            sid, action = m.group(2).rsplit("/", 1)
            if action == "runtime":
                applied = turns.set_runtime(home, sid, d, profile=pid)
                guard = next((row for row in applied.values() if row.get("status") == "confirmation_required"), None)
                if guard:
                    return self.send(200, {"applied": {}, "timing": "confirm", "confirm": guard})
                # A deferred pick lands at the next claim; polling here delays the picker and
                # still reads the old policy throughout a long-running turn. A pick Hermes can't resolve
                # right now (next_send) rides the next message, which tries it again without blocking.
                deferred = any(row.get("status") in ("deferred", "next_send") for row in applied.values())
                return self.send(200, {"applied": applied, "timing": "next_turn" if deferred else "saved",
                                       "policy": (session_runtime(pid, sid) or {}).get("policy")})
            if action in ("schedule", "scheduled", "unschedule"):
                return self._schedule(pid, sid, action, d)
            text = str(d.get("text") or "").strip()
            if action == "send-receipt":
                return self.send(200, turns.match_receipt(pid, sid, text or "Describe the attached media.", d, admissions_dir()))
            if d.get("attachments") and action != "send-once":
                return self.send(400, {"error": "Media requires a durable send."})
            if not text and not d.get("attachments"):
                return self.send(400, {"error": "Empty message."})
            if not text:
                text = "Describe the attached media."
            prepare_voice = bridge_voice.prepare_send(d, self.device_claims["did"], received,
                                                    STATE_DIR / "diagnostics" / "voice-latency.jsonl")
            if action == "send-once" or "submission_id" in d:
                turn = turns.start_primary(pid, home, sid, text, d, d.get("submission_id"), d.get("project_context"),
                                           admissions_dir(), lambda: persona_scope(pid, sid, prepare_workspace_turn(pid, sid, d)),
                                           restore_send_workspace, d.get("attachments"), d.get("video_analysis_consent") is True,
                                           device_id=self.device_claims["did"], prepare_voice=prepare_voice)
                turn.device_id = turn.device_id or self.device_claims["did"]
                return self.send(202, turn.summary())
            workspace = persona_scope(pid, sid, prepare_workspace_turn(pid, sid, d))
            try:
                turn = turns.start_turn(pid, home, sid, text, {k: d.get(k) for k in ("provider", "model", "effort", "reset_model", "reset_effort")},
                                        workspace=workspace, device_id=self.device_claims["did"], prepare_voice=prepare_voice)
            except BaseException:
                if workspace:
                    try:
                        workspace["store"].discard_output(workspace["output_dir"])
                    except Exception:
                        pass
                raise
            turn.device_id = turn.device_id or self.device_claims["did"]
            return self.send(202, turn.summary())
        except turns.TurnError as e:
            return self.send(e.code, {"error": str(e)})
        except bridge_uploads.UploadError as e:
            body = {"error": str(e)}
            if e.offset is not None:
                body["offset"] = e.offset
            return self.send(e.code, body)
        except WorkspaceError as e:
            return self.send(e.code, {"error": str(e)})
        except Exception as e:
            if client_went_away(e):
                self.close_connection = True  # the phone hung up mid-reply: nothing failed, nobody is listening
                return
            log("chat route %s failed: %s: %s (at %s)" % (path, type(e).__name__, e, fault_site(e)))
            return self.send(*failure_reply(e))

    def _schedule(self, pid, sid, action, d):
        store = schedule_store()
        if store is None:
            return self.send(503, {"error": "Scheduling isn't available on this Mac right now."})
        try:
            if action == "schedule":
                if d.get("attachments"):
                    return self.send(400, {"error": "Send later doesn't support attachments."})
                options = turns.clean_choice(d)
                if (project := d.get("project_context")) is not None:
                    if not isinstance(project, str) or not _WS_ID.fullmatch(project):
                        return self.send(400, {"error": "Bad project."})
                    if pid not in workspace_grants().get(project, ()) or workspace_store().project_for(pid, sid) != project:
                        return self.send(403, {"error": "That chat doesn't belong to this project."})
                    options["project_context"] = project
                row = store.add(pid, sid, d.get("text"), d.get("at"), reason=d.get("reason"), options=options)
                return self.send(201, {"scheduled": row, "waiting": store.list(pid, sid)})
            if action == "unschedule":
                gone = store.cancel(pid, sid, str(d.get("id") or ""))
                return self.send(200 if gone else 404, {"cancelled": gone, "waiting": store.list(pid, sid)})
            return self.send(200, {"waiting": store.list(pid, sid, include_done=bool(d.get("all")))})
        except bridge_schedule.ScheduleError as e:
            return self.send(e.code, {"error": str(e)})

    def json_body(self):
        try:
            d = json.loads(self.body() or b"{}")
            return d if isinstance(d, dict) else {}
        except Exception:
            return {}

    def tail(self, turn, offset):
        """SSE of a turn's buffered events from `offset`; resumable with Last-Event-ID."""
        try:
            with STREAMS.watch(self.device_claims, self.authed, self.connection) as valid:
                if not valid:
                    if getattr(self, "registry_busy", False):
                        return self.send(503, {"error": "Your Mac is busy for a moment. Trying again.", "retry": True})
                    return self.send(401, {"error": "Sign in again."})
                attach, detach = getattr(turn, "attach", None), getattr(turn, "detach", None)
                if attach:
                    attach(self.device_claims["did"])  # who is streaming it (pushes go by presence, not by open sockets)
                try:
                    self._authorized_tail(turn, offset)
                finally:
                    if detach:
                        detach(self.device_claims["did"])
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass

    def _authorized_tail(self, turn, offset):
        try:
            supported = self.headers.get("X-Hermes-Replay") == "checkpoint-v1"
            # Check before sending headers so older clients receive an actionable HTTP error.
            # A durable turn can be attached by a new bridge process with the same ID.
            # Its new sequence space may already overlap the old cursor numerically.
            claimed_epoch = self.headers.get("X-Hermes-Replay-Epoch")
            reset = supported and ((offset > 0 and claimed_epoch != turn.replay_epoch)
                                   or (offset == 0 and getattr(turn, "restored", False)))
            batch, offset, done, gap = turn.replay(offset, timeout=0, reset=reset)
            if gap and not supported:
                return self.send(410, {"error": "Live history expired. Update Hermes Mobile to reconnect."})
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("X-Hermes-Replay-Epoch", turn.replay_epoch)
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Accel-Buffering", "no")
            self.send_header("Connection", "close")
            self.end_headers()
            self.close_connection = True
            while True:
                if gap and not supported:
                    break  # The next HTTP request receives 410.
                if batch:
                    self.wfile.write(b"".join(batch))
                    self.wfile.flush()
                if done:
                    break
                batch, offset, done, gap = turn.replay(offset)
                if not batch and not done:
                    self.wfile.write(b": keepalive\n\n")
                    self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass

    def _guarded(self):
        """A handler that raises would close the socket with no reply; the phone then sees a transport
        failure and Tailscale Serve reports 502. Answer once instead, unless a reply already started."""
        self._replied = False
        try:
            return self.route()
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            self.close_connection = True
        except Exception as error:
            # Where it broke, not just its type: "Unhandled KeyError on GET /m/health" alone (bridge.log, twice
            # after a restart) gave no way to find the line.
            log("Unhandled %s on %s %s: %s (at %s)" % (type(error).__name__, self.command, urlsplit(self.path).path,
                                                       str(error)[:200], fault_site(error)))
            self.close_connection = True
            if not self._replied:
                try:
                    self.send(500, {"error": "The bridge could not handle this request."}, close=True)
                except OSError:
                    pass

    def send_response(self, code, message=None):
        self._replied = True
        super().send_response(code, message)

    def do_HEAD(self):
        if re.fullmatch(r"/m/chat/[^/]+/[^/]+/(?:media/[0-9a-f]{64}|file)", urlsplit(self.path).path):
            return self._guarded()
        return self.send(405, {"error": "method not allowed"})

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = lambda self: self._guarded()

    def login(self):
        who = (self.headers.get("Tailscale-User-Login") or "local").strip().lower()[:120]
        with FAILS_LOCK:
            f = FAILS.setdefault(who, {"n": 0, "until": 0.0})
            if time.time() < f["until"]:
                return self.send(429, {"error": "Too many attempts. Wait a minute."})
        d = self.json_body()
        given = str(d.get("password", ""))
        with LOGIN_GATE:  # one check at a time: parallel requests can't multiply the guess rate
            with FAILS_LOCK:
                if time.time() < f["until"]:
                    return self.send(429, {"error": "Too many attempts. Wait a minute."})
            auth = bridge_dashboard_auth.credentials(HERMES)
            user, pw, hashed = auth["username"], auth["password"], auth["password_hash"]
            username_ok = hmac.compare_digest(str(d.get("username", "")).encode(), user.encode())
            password_ok = hmac.compare_digest(given.encode(), pw.encode()) if pw else scrypt_matches(given, hashed)
            ok = bool(user and (pw or hashed)) and username_ok and password_ok
            if not ok:
                time.sleep(0.6)
                with FAILS_LOCK:
                    f["n"] += 1
                    if f["n"] >= 5:
                        f["n"], f["until"] = 0, time.time() + 60
                log("login failed for %r" % who)
                return self.send(401, {"error": "Wrong username or password."})
            with FAILS_LOCK:
                f["n"] = 0
        log("login ok for %r device %r" % (who, str(d.get("device", ""))[:60]))
        owner = self.login_elevates_to_owner()
        try:
            token = make_token(str(d.get("device", "iphone")), owner=owner, method="password")
        except (bridge_owner.OwnerError, OSError):
            token = make_token(str(d.get("device", "iphone")), method="password")
        return self.send(200, {"token": token, "ttl": TOKEN_TTL})

    def _native_timeline(self, pid, tail, query):
        """Serve a timeline page from SQLite when the session has no compression lineage.

        Any other transcript request, including an explicit compacted view, stays on the gateway.
        """
        match = re.fullmatch(r"/api/sessions/([^/]+)/messages", tail)
        if match is None:
            return None
        parsed = parse_qs(query, keep_blank_values=True)
        if set(parsed) - {"include_compacted", "offset", "limit", "order"} or any(len(v) != 1 for v in parsed.values()):
            return None
        if (parsed.get("include_compacted") or ["false"])[0].lower() not in ("", "0", "false"):
            return None
        order = (parsed.get("order") or [None])[0]
        if order not in (None, "oldest", "latest"):
            return None
        try:
            offset = int((parsed.get("offset") or ["0"])[0])
            raw_limit = (parsed.get("limit") or [None])[0]
            requested = None if raw_limit is None else int(raw_limit)
        except (TypeError, ValueError):
            return None
        if offset < 0 or (requested is not None and requested < 0):
            return None
        default_page = requested is None
        latest = order == "latest" or (order is None and default_page)
        limit = 500 if default_page else min(requested, 500)
        try:
            return native_timeline_page(pid, unquote(match.group(1)), limit, offset, latest)
        except Exception:
            return None

    def proxy(self, path, query):
        m = re.match(r"^/m/p/([^/]+)(/.*)$", path)
        if not m or not PASS.match(m.group(2)) or ".." in path:
            return self.send(404, {"error": "not found"})
        pid, tail = m.group(1), m.group(2)
        # Reads, plus PATCH of a session's flags (pin / archive / title). Turns, model switches and
        # anything else that writes go through /m/chat, never straight to the gateway.
        if not (self.command == "GET" or (self.command == "PATCH" and re.match(r"^/api/sessions/[^/]+$", tail))):
            return self.send(405, {"error": "method not allowed"})
        key = key_for(pid)
        if not key:
            return self.send(404, {"error": "unknown or unreachable bot"})
        data = self.body() if self.command in ("POST", "PATCH") else None
        up = (tail if pid == "default" else "/p/%s%s" % (pid, tail)) + ("?" + query if query else "")
        headers = {"Authorization": "Bearer " + key, "Accept": self.headers.get("Accept", "*/*")}
        for h in ("Last-Event-ID", "Idempotency-Key"):
            if self.headers.get(h):
                headers[h] = self.headers[h]
        if data:
            headers["Content-Type"] = self.headers.get("Content-Type", "application/json")
        stream = tail.endswith("/events")
        if not stream and self.command == "GET" and self.headers.get("X-Hermes-Transcript") == "timeline-v1":
            compact = H._native_timeline(self, pid, tail, query)
            if compact is not None:
                tag = '"' + hashlib.sha256(compact).hexdigest() + '"'
                if self.headers.get("If-None-Match") == tag:
                    return self.send(304, validator=tag)
                return self.send(200, compact, validator=tag)
        c = http.client.HTTPConnection(*UPSTREAM, timeout=900 if stream else 120)
        try:
            c.request(self.command, up, body=data, headers=headers)
            upstream_socket = c.sock
            r = c.getresponse()
        except Exception as e:
            c.close()
            return self.send(502, {"error": "Hermes gateway is not answering (%s)." % type(e).__name__})
        try:
            if not stream:
                try:
                    raw = r.read()
                except (OSError, http.client.HTTPException):
                    # A reset here is upstream. The phone is still connected and needs a reply.
                    return self.send(502, {"error": "Hermes gateway disconnected before finishing its response."})
                if (r.status == 200 and self.command == "GET" and self.headers.get("X-Hermes-Transcript") == "timeline-v1"
                        and re.fullmatch(r"/api/sessions/[^/]+/messages", tail)):
                    try:
                        compact = timeline_page(raw, pid)
                    except (ValueError, TypeError, KeyError, AttributeError):
                        pass  # Preserve the gateway response for older or unrecognized schemas.
                    else:
                        tag = '"' + hashlib.sha256(compact).hexdigest() + '"'
                        if self.headers.get("If-None-Match") == tag:
                            return self.send(304, validator=tag)
                        return self.send(200, compact, validator=tag)
                self.send(r.status, raw, r.getheader("Content-Type") or "application/json")
                return
            self.send_response(r.status)
            self.send_header("Content-Type", r.getheader("Content-Type") or "text/event-stream")
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Accel-Buffering", "no")
            self.send_header("Connection", "close")
            self.end_headers()
            self.close_connection = True
            with STREAMS.watch(self.device_claims, self.authed, self.connection, upstream_socket) as valid:
                if valid:
                    while True:
                        chunk = r.read1(8192)
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                        self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass  # the phone went away; /v1/runs keeps running on the gateway and can be re-attached
        finally:
            c.close()


if __name__ == "__main__":
    def _service_state():
        """The state dir the installed service uses, when this shell doesn't relocate it itself."""
        if os.environ.get("HERMES_MOBILE_STATE_DIR"):
            return STATE_DIR
        import bridge_doctor
        relocated = bridge_doctor._service_env().get("HERMES_MOBILE_STATE_DIR")
        return Path(relocated) if relocated else STATE_DIR

    if "--doctor" in sys.argv[1:]:
        import bridge_doctor
        sys.exit(bridge_doctor.report(bridge_doctor.run(HERMES, PORT, profile_ids, profile_home, state_dir=_service_state()),
                                      "--json" in sys.argv))
    if sys.argv[1:] == ["--push-test"]:
        # One-command self-test: a test notification to every phone registered for push, with APNs's answer for each.
        import bridge_doctor
        _state = _service_state()
        sys.exit(bridge_doctor.push_test(_devices(_state), push_status_path(_state), log))
    if sys.argv[1:] == ["--push-log"]:
        # Why a notification did or didn't arrive: the newest decisions, one line each.
        for e in bridge_push.recent_decisions(_service_state() / "push" / "log.jsonl", 40):
            print("%s  %-8s %-9s %s/%s  device %s  %s: %s" % (
                time.strftime("%m-%d %H:%M:%S", time.localtime(e.get("at", 0))), e.get("kind"), e.get("origin"),
                e.get("profile"), str(e.get("session"))[:28], e.get("device") or "-", e.get("outcome"), e.get("reason")))
        sys.exit(0)
    if sys.argv[1:] == ["--pair-code"]:
        print(devices().offer()["code"])
        sys.exit(0)
    if sys.argv[1:] == ["--list-devices"]:
        print(json.dumps(devices().active(), indent=2))
        sys.exit(0)
    if sys.argv[1:2] == ["--revoke-device"]:
        if len(sys.argv) != 3 or not re.fullmatch(r"[a-f0-9]{32}", sys.argv[2]):
            sys.exit("Use --revoke-device ID from --list-devices.")
        sys.exit(0 if devices().revoke(sys.argv[2]) else "Device not found or already revoked.")
    if "--set-owner-pin" in sys.argv:  # local seam only: the PIN is typed here, never sent over HTTP
        import getpass
        pin, again = getpass.getpass("New 4-digit deletion PIN: "), getpass.getpass("Repeat it: ")
        if pin != again or not bridge_owner.valid_pin(pin):
            sys.exit("The PINs must match and be exactly 4 digits. Nothing changed.")
        bridge_owner.set_pin(owner_dir(), pin)
        print("Deletion PIN set.")
        sys.exit(0)
    if "--clear-owner-pin" in sys.argv:
        bridge_owner.clear_pin(owner_dir())
        print("Deletion PIN cleared.")
        sys.exit(0)
    if "--rotate-owner-sessions" in sys.argv:
        bridge_owner.rotate_epoch(owner_dir())
        print("Owner sessions rotated: owners must sign in again.")
        sys.exit(0)
    if len(sys.argv) >= 2 and sys.argv[1] == "--issue-token":
        # Pair a device without typing the password: prints a token to paste into the app.
        name = [a for a in sys.argv[2:] if not a.startswith("--")]
        print(make_token(name[0] if name else "paired-device", owner="--owner" in sys.argv))
        sys.exit(0)
    threading.Thread(target=_key_watcher, name="key-watcher", daemon=True).start()
    threading.Thread(target=_schedule_loop, name="schedule", daemon=True).start()
    threading.Thread(target=_autoprojects_loop, name="autoprojects", daemon=True).start()
    srv = Server((os.environ.get("HERMES_MOBILE_BIND", "127.0.0.1"), PORT), H)
    if turns is not None:
        turns.bridge_media.UPLOADS = uploads_dir()
        bridge_uploads.prune(uploads_dir())
        if turns.digests_enabled():
            # Universal media: a video or audio upload starts its digest the moment its checksum verifies.
            def _digest_upload(path, meta):
                turns.bridge_digest.ensure(path, sha=meta.get("sha256"), name=meta.get("filename"), mime=meta.get("mime"))
            bridge_uploads.ON_COMPLETE = _digest_upload
            threading.Thread(target=turns.bridge_digest.prune, name="digest-prune", daemon=True).start()
        turns.recover_primary(admissions_dir(), profile_home, restore_send_workspace)
        # The fast voice lane builds its lean client now (a cold import takes about 2 s), never on a voice turn.
        turns.bridge_lane.prewarm()
        bridge_lane_sink.prewarm()  # and, when it records, Hermes's storage modules (about 130 ms cold)
        for pid in profile_ids():
            turns.bridge_media.prune_clips(profile_home(pid))
    # Restore phone-owned turns first so the watcher doesn't race them for the same finished reply.
    push_watch = bridge_push_watch.Watcher(pusher(), _homes, LINEAGE, STATE_DIR / "push" / "watch.json",
                                           log=lambda message: log(message))
    push_watch.tick()
    push_watch.start()
    srv.daemon_threads = True
    log("Hermes Mobile bridge on http://%s:%d -> gateway %s:%d" % (srv.server_address[0], PORT, *UPSTREAM))
    bridge_battery.start()
    srv.serve_forever()
