"""APNs push for Hermes Mobile: tells the phone when a chat needs it, whether the app is open or not.

Two sources feed one announcer (`Pusher.announce`):
- Turns the bridge runs for a phone (`Pusher.notify`, from bridge_turns' event hook): replies, failures,
  approvals and Hermes's questions, the moment they happen.
- Every other turn Hermes runs, wherever it started (the desktop app, T3, the CLI, a cron job, a background
  process or subagent reporting back): bridge_push_watch reads each bot's state.db and announces what finished.

Whether a phone is told is decided per phone, per event (`decide`), and every decision is logged with its
reason, so "why didn't I get it" has an answer in bridge.log and in STATE_DIR/push/log.jsonl:
- The person turned that kind of notification off on that phone: suppressed.
- The app is on screen showing that very chat: suppressed (the chat shows it).
- Anything else pushes. The app's foreground report expires FOREGROUND_TTL seconds after its last heartbeat,
  so an app that was suspended, killed or lost its network can never hold notifications back for long.

Owner delivery takes precedence. Registered phones can use an encrypted relay when no owner key is configured.
Other phones receive the local feed.

    HERMES_MOBILE_PUSH_RELAY     HTTPS relay origin, or off to disable

    HERMES_MOBILE_APNS_KEY_PATH  path to the AuthKey_XXXX.p8 from Apple Developer > Keys
    HERMES_MOBILE_APNS_KEY_ID    the key's 10-character ID
    HERMES_MOBILE_APNS_TEAM_ID   the Apple team's 10-character ID
    HERMES_MOBILE_APNS_TOPIC     the app's bundle ID, for app builds that don't report their own
                                 (default com.example.hermesmobile)
    HERMES_MOBILE_APNS_HOST      testing only: send to this https origin (a local mock APNs) instead of Apple

Relay encryption uses cryptography. Direct ES256 signing uses `cryptography` when the bridge's Python has it and otherwise
the system `openssl`; delivery uses the system `curl --http2`. Tokens, the JWT and key contents are never
logged, and the JWT never appears on a command line. Notification text (the chat title and the first line of
the reply, error or question) goes to Apple inside the encrypted APNs request; iOS shows it on a locked phone
only when the person allows previews there.
"""
from concurrent.futures import ThreadPoolExecutor
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import unicodedata
import shutil
import subprocess
import threading
import time

import bridge_push_relay as relay
import urllib.error
import bridge_silence

DEFAULT_TOPIC = "com.example.hermesmobile"  # HERMES_BUNDLE_ID's default in App/Config/Base.xcconfig
HOSTS = {"production": "https://api.push.apple.com", "sandbox": "https://api.sandbox.push.apple.com"}
JWT_LIFETIME = 50 * 60  # Apple rejects tokens older than an hour...
JWT_MIN_INTERVAL = 20 * 60  # ...and answers TooManyProviderTokenUpdates to a new one sooner than this
# The app reports "on screen" when it becomes active and every HEARTBEAT seconds after (PushRegistration.swift).
# A report older than this no longer counts: the app was suspended or killed without saying so.
FOREGROUND_TTL = 10  # legacy clients only; new iPhones decide at presentation time
LOCAL_TTL = 120  # only for an active app or one still in its background grace period


def _transient(status, reason):
    return (status == 0 and reason == "transport") or status == 429 or 500 <= status < 600
TOKEN_RE = re.compile(r"[0-9a-f]{32,400}")
ACCOUNT_RE = re.compile(r"[A-Za-z0-9._:-]{1,128}")
TOPIC_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9.-]{0,154}")  # a bundle ID
HOST_RE = re.compile(r"https://[A-Za-z0-9.-]+(:[0-9]{1,5})?")
SESSION_RE = re.compile(r"[A-Za-z0-9._:-]{1,200}")
PROFILE_RE = re.compile(r"[a-z0-9_-]{1,64}")
# The token itself is dead. DeviceTokenNotForTopic is not here: it means the topic (configuration) is wrong,
# and dropping on it would erase every phone's token over a typo in HERMES_MOBILE_APNS_TOPIC.
DEAD_REASONS = {"BadDeviceToken", "Unregistered"}
TOPIC_REASONS = {"DeviceTokenNotForTopic", "TopicDisallowed", "BadTopic", "MissingTopic"}
PROVIDER_REASONS = {"InvalidProviderToken", "ExpiredProviderToken", "MissingProviderToken"}

# What a phone can turn off, each on unless it says otherwise (Settings > Notifications in the app).
CATEGORIES = ("replies", "failures", "approvals", "tasks")
KIND_CATEGORY = {"reply": "replies", "failure": "failures", "approval": "approvals", "question": "approvals",
                 "task": "tasks"}
# Hermes is waiting on the person: break through Focus (needs the Time Sensitive entitlement on the app).
TIME_SENSITIVE = {"approval", "question"}
# A phone that was offline gets the newest notification for each event when it comes back, within this long.
EXPIRY = {"reply": 24 * 3600, "failure": 24 * 3600, "task": 24 * 3600, "approval": 6 * 3600, "question": 6 * 3600}
# The bridge's turn events and the kind of notification each one is.
EVENT_KINDS = {"run.completed": "reply", "run.failed": "failure", "approval.request": "approval",
               "clarify.request": "question"}
PROMPT_EVENTS = ("approval.request", "clarify.request")
TURN_EVENTS = tuple(EVENT_KINDS)
TEST_COLLAPSE_ID = "hermes-push-test"
TITLE_LIMIT, BODY_LIMIT = 80, 178
FALLBACK = {"reply": "Your reply is ready.", "failure": "Open the chat for details.",
            "approval": "Open the chat to review the request.", "question": "Open the chat to answer.",
            "task": "A background task finished."}
TEST_COPY = ("{bot}", "Push notifications from your Mac work.")
# A reply or a finished background task that lands this soon after the same phone was last buzzed for the same chat
# arrives without a sound or a screen wake: a reply and the background result that trails it seconds later should
# buzz once, not twice. It is only for trailing news. Anything the person may be waiting on always sounds:
# approvals, questions and failures, the answer to a message they sent, and the first alert
# after they opened or wrote in the chat (Pusher.heard).
FOLLOW_UP_QUIET = 90
QUIET_KINDS = ("reply", "task")


def destination_identifier(account, profile, session):
    """Mirror of ReplyDestination.identifier in App/Sources/ReplyNotifier.swift: the notification's thread-id,
    so a chat's notifications group together."""
    return "".join("%d:%s" % (len(part.encode()), part) for part in (account, profile, session))


def collapse_id(account, profile, session, key=None):
    """apns-collapse-id allows 64 bytes, so it is a SHA-256 prefix. Without `key` it is the chat's own id (the
    app's local notification uses the same value). With `key` it names one event, so one chat's notifications
    stack like a conversation's messages instead of hiding each other, and a retried event replaces itself."""
    ident = destination_identifier(account, profile, session) + ("" if key is None else "\x00" + key)
    return hashlib.sha256(ident.encode()).hexdigest()[:32]


def chat_key(profile, root):
    """One chat across its compression segments: the bot and the session its lineage starts at."""
    return "%s/%s" % (profile, root)


def _joins_previous(ch):
    """True for a code point that belongs to the character before it: a joiner, a variation selector, a skin
    tone, a combining mark or a tag (subdivision flags). Cutting before one leaves half an emoji on screen."""
    o = ord(ch)
    return (ch in "\u200d\ufe0e\ufe0f" or 0x1F3FB <= o <= 0x1F3FF or 0xE0020 <= o <= 0xE007F
            or 0x20D0 <= o <= 0x20FF or unicodedata.category(ch) in ("Mn", "Me"))


def _cut(text, n):
    """text[:n], moved back so it never splits an emoji or an accented letter."""
    while 0 < n < len(text) and (_joins_previous(text[n]) or text[n - 1] == "\u200d"):
        n -= 1
    # Flags are pairs of regional indicators: never keep an odd one.
    run = 0
    while n - run > 0 and 0x1F1E6 <= ord(text[n - run - 1]) <= 0x1F1FF:
        run += 1
    return text[:n - (run % 2)]


def short(text, limit):
    text = " ".join(str(text or "").split())
    return text if len(text) <= limit else _cut(text, limit - 1).rstrip() + "…"


_FENCE = re.compile(r"^\s*(```|~~~)")
_LINK = re.compile(r"!?\[([^\]]*)\]\([^)]*\)")
_LEAD = re.compile(r"^\s*(#{1,6}\s+|>\s*|[-*+]\s+|\d+[.)]\s+)+")


def first_line(markdown, limit=BODY_LIMIT):
    """The first line of real words in a reply, as plain text: what a notification shows. Mirrors Headline.of
    in App/Sources/ReplyNotifier.swift, but keeps the whole line rather than its first sentence."""
    fenced = False
    for raw in str(bridge_silence.strip_trailing(markdown or "")).splitlines():
        if _FENCE.match(raw):
            fenced = not fenced
            continue
        if fenced or raw.strip().startswith("|"):
            continue
        line = _LINK.sub(r"\1", _LEAD.sub("", raw))
        line = re.sub(r"(\*\*|__|`|~~)", "", line).strip(" *_")
        if len(re.sub(r"\W", "", line)) >= 2:
            return short(line, limit)
    return None


class Alert:
    """One thing a person may want to hear about. `session` is the chat to open (the id the inbox lists);
    `chat` the lineage-stable key that unread state and the "is it on screen" check compare."""

    def __init__(self, kind, profile, session, chat, title, subtitle, body, key, origin="phone", silent=False,
                 asked_at=None):
        self.kind, self.profile, self.session, self.chat = kind, profile, session, chat
        self.title, self.subtitle, self.body, self.key, self.origin = title, subtitle, body, key, origin
        # Hermes ended the turn on a "say nothing" marker (bridge_silence): there is nothing to tell anyone.
        self.silent = silent
        # When a person asked for this (a message sent from a phone). None for news nobody asked for just now:
        # a background result, a cron job.
        self.asked_at = asked_at

    def __repr__(self):
        return "Alert(%s %s %s)" % (self.kind, self.chat, self.key)


def alert_payload(alert, account, badge=None, quiet=False):
    """`quiet`: a follow-up shortly after this chat's last notification (FOLLOW_UP_QUIET). It still lands in
    Notification Center and updates the badge, but makes no sound and doesn't wake the screen."""
    root = alert.chat.split("/", 1)[1] if "/" in alert.chat else alert.session
    urgent = alert.kind in TIME_SENSITIVE
    quiet = quiet and not urgent
    aps = {"alert": {"title": short(alert.title, TITLE_LIMIT), "body": short(alert.body, BODY_LIMIT)},
           "category": "reply",
           "thread-id": destination_identifier(account, alert.profile, root),
           "interruption-level": "time-sensitive" if urgent else "passive" if quiet else "active",
           "relevance-score": 1.0 if urgent else 0.5}
    if not quiet:
        aps["sound"] = "default"
    if alert.subtitle:
        aps["alert"]["subtitle"] = short(alert.subtitle, TITLE_LIMIT)
    if badge is not None:
        aps["badge"] = badge
    return {"aps": aps, "account": account, "profile": alert.profile, "session": alert.session, "kind": alert.kind}


def test_payload(bot):
    """`--push-test`: no chat to open, so a tap just brings the app forward."""
    title, body = TEST_COPY
    return {"aps": {"alert": {"title": title.format(bot=bot), "body": body}, "sound": "default",
                    "thread-id": TEST_COLLAPSE_ID}}


def decide(alert, prefs, here, visible_chat):
    """Whether one phone is told about `alert`, and why: (push, reason). `here` is a fresh "on screen" report
    from that phone, `visible_chat` the chat key it showed then (None: the inbox, Settings, another tab)."""
    category = KIND_CATEGORY[alert.kind]
    if prefs.get(category) is False:
        return False, "%s are off on this device" % category
    if here and visible_chat is not None and visible_chat == alert.chat:
        return False, "the chat is on screen"
    return True, "the app is open on another screen" if here else "the app is not on screen"


def _b64(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def _der_to_raw(der):
    """ECDSA DER signature to the fixed 64-byte r||s that JWS ES256 wants."""
    if len(der) < 8 or der[0] != 0x30:
        raise ValueError("bad signature")
    pos = 2 + (der[1] & 0x7F if der[1] & 0x80 else 0)
    parts = []
    for _ in range(2):
        if der[pos] != 0x02:
            raise ValueError("bad signature")
        size = der[pos + 1]
        parts.append(int.from_bytes(der[pos + 2:pos + 2 + size], "big"))
        pos += 2 + size
    return b"".join(value.to_bytes(32, "big") for value in parts)


def _sign_cryptography(key_path, message):
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature
    key = serialization.load_pem_private_key(Path(key_path).read_bytes(), password=None)
    if not isinstance(key, ec.EllipticCurvePrivateKey) or key.curve.name != "secp256r1":
        raise ValueError("APNs keys are P-256")
    r, s = decode_dss_signature(key.sign(message, ec.ECDSA(hashes.SHA256())))
    return r.to_bytes(32, "big") + s.to_bytes(32, "big")


def _sign_openssl(key_path, message):
    openssl = shutil.which("openssl") or "/usr/bin/openssl"
    done = subprocess.run([openssl, "dgst", "-sha256", "-sign", str(key_path)], input=message,
                          capture_output=True, timeout=10, check=True)
    return _der_to_raw(done.stdout)


def sign_es256(key_path, message):
    try:
        return _sign_cryptography(key_path, message)
    except ImportError:
        return _sign_openssl(key_path, message)


def make_jwt(key_path, key_id, team_id, now, sign=sign_es256):
    head = _b64(json.dumps({"alg": "ES256", "kid": key_id}, separators=(",", ":")).encode())
    claims = _b64(json.dumps({"iss": team_id, "iat": int(now)}, separators=(",", ":")).encode())
    signing_input = ("%s.%s" % (head, claims)).encode()
    return "%s.%s" % (signing_input.decode(), _b64(sign(key_path, signing_input)))


def _curl_quote(text):
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'


def curl_send(url, headers, body, timeout=20):
    """POST over HTTP/2 with the system curl. Returns (status, reason). The request, including the
    authorization header, goes to curl on stdin as a config file so it never shows in `ps`."""
    lines = ["url = " + _curl_quote(url), "request = POST", "http2", "silent", "show-error",
             "max-time = %d" % timeout, 'write-out = "\\n%{http_code}"']
    lines += ["header = " + _curl_quote("%s: %s" % item) for item in headers.items()]
    lines.append("data-raw = " + _curl_quote(body))
    try:
        done = subprocess.run(["/usr/bin/curl", "--config", "-"], input="\n".join(lines).encode(),
                              capture_output=True, timeout=timeout + 5)
    except (OSError, subprocess.SubprocessError):
        return 0, "transport"
    out = done.stdout.decode("utf-8", "replace")
    text, _, code = out.rpartition("\n")
    if not code.isdigit() or int(code) == 0:
        return 0, "transport"
    reason = ""
    if int(code) != 200:
        try:
            reason = str(json.loads(text).get("reason") or "")
        except (ValueError, AttributeError):
            pass
    return int(code), reason


class Config:
    def __init__(self, key_path, key_id, team_id, topic, host=None):
        self.key_path, self.key_id, self.team_id, self.topic = key_path, key_id, team_id, topic
        self.host = host  # None: Apple's hosts. Set only to test against a local mock APNs.

    @classmethod
    def from_env(cls, env=None):
        env = os.environ if env is None else env
        key = (env.get("HERMES_MOBILE_APNS_KEY_PATH") or "").strip()
        key_id = (env.get("HERMES_MOBILE_APNS_KEY_ID") or "").strip()
        team = (env.get("HERMES_MOBILE_APNS_TEAM_ID") or "").strip()
        if not (key and key_id and team and Path(key).expanduser().is_file()):
            return relay.configured(env)
        topic = (env.get("HERMES_MOBILE_APNS_TOPIC") or "").strip() or DEFAULT_TOPIC
        host = (env.get("HERMES_MOBILE_APNS_HOST") or "").strip().rstrip("/")
        return cls(str(Path(key).expanduser()), key_id, team, topic, host if HOST_RE.fullmatch(host) else None)

    def url(self, env, token):
        return "%s/3/device/%s" % (self.host or HOSTS.get(env, HOSTS["production"]), token)


def subtitle_for(kind, bot, worked=None):
    """The line under the chat title: who, and what happened."""
    if kind == "reply":
        return bot + (" · finished after %d min" % (worked // 60) if worked and worked >= 60 else "")
    return bot + {"failure": " could not finish", "approval": " needs your approval",
                  "question": " has a question", "task": " · background task finished"}[kind]


class Pusher:
    """`devices` is a bridge_devices.Devices; `config` a callable returning Config or None (read per use so
    a key added later works after a restart without code changes); `title` maps a profile id to a bot name;
    `chat_title(profile, session)` names a chat and `resolve(profile, session)` gives the session its lineage
    starts at (both read state.db, see bridge_push_watch); `status` is a JSON file that keeps the last APNs
    answers for `--doctor` and `journal` a JSON-lines log of every decision (no tokens, no secrets)."""

    CLAIM_SECONDS = 15 * 60

    def __init__(self, devices, config=lambda: Config.from_env(), title=lambda profile: profile,
                 send=curl_send, sign=sign_es256, clock=time.time, log=lambda message: None, inline=False,
                 status=None, journal=None, chat_title=lambda profile, session: None,
                 resolve=lambda profile, session: session, live_turns=lambda: ()):
        self.devices, self.config, self.title = devices, config, title
        self.send, self.sign, self.clock, self.log = send, sign, clock, log
        self.chat_title, self.resolve, self.live_turns = chat_title, resolve, live_turns
        self.inline = inline  # tests run the send on the calling thread
        self.status = Path(status) if status else None
        self.journal = Path(journal) if journal else None
        self.seen = {}  # device id -> (on screen, reported at, chat key on screen or None)
        self.last_sound = {}  # (chat key, device id) -> when that phone was last buzzed for that chat
        self.claims = []  # (profile, session ids, started, ended): bridge turns this pusher announced
        self.lock = threading.Lock()
        self.jwt = None  # (key identity, minted at, token, rejected by APNs)
        self.pool = ThreadPoolExecutor(max_workers=2, thread_name_prefix="apns")
        self.queued = set()  # event sequence numbers already submitted to the pool

    # Presence and read state, reported by the app.

    def presence(self, device, away, following=True, visible=None):
        """The app is on screen (`away` False, showing chat `visible` = (profile, session) or nothing in
        particular) or it left. `following` is accepted from older apps and no longer matters: a phone that is
        not on screen is told at once, because only the bridge sees a run all the way to its end."""
        chat = None
        if not away and visible:
            chat = chat_key(visible[0], self._root(visible[0], visible[1]))
            self.devices.mark_read(chat)  # viewing the chat reads it even if /m/push/read raced cold launch
        with self.lock:
            self.seen[device] = (not away, self.clock(), chat)
            # A phone showing the chat may have hidden the last alert itself: the next one must be heard.
            self.last_sound.pop((chat, device), None)

    def here(self, device, now=None):
        """(on screen, chat key on screen) from a report no older than FOREGROUND_TTL."""
        now = self.clock() if now is None else now
        with self.lock:
            entry = self.seen.get(device)
        if not entry or not entry[0] or not 0 <= now - entry[1] < FOREGROUND_TTL:
            return False, None
        return True, entry[2]

    def read(self, profile, session):
        """A device opened this chat: it stops counting toward the badge everywhere. Returns the badge."""
        chat = chat_key(profile, self._root(profile, session))
        self.heard(chat)
        return self.devices.mark_read(chat)[0]

    def heard(self, chat):
        """A person opened or wrote in `chat`: whatever comes next is news to them again, on every phone."""
        with self.lock:
            for key in [k for k in self.last_sound if k[0] == chat]:
                del self.last_sound[key]

    def badge(self):
        return self.devices.unread(self.clock())

    def _root(self, profile, session):
        try:
            return self.resolve(profile, session) or session
        except Exception:  # an unreadable state.db must not cost the notification
            return session

    # Turns this bridge runs for a phone.

    def notify(self, turn, event, fields):
        """Called from Turn.push for outcome, approval and question events. Never raises, never blocks the turn."""
        try:
            if event not in TURN_EVENTS:
                return
            prompt = event in PROMPT_EVENTS
            key = "%s:%s:%s" % (event, fields.get("execution_generation"), fields.get("request_id")) if prompt else event
            with turn.cond:
                if key in turn.alerted or (not prompt and turn.notified):
                    return
                turn.alerted.add(key)
                if not prompt:
                    turn.notified = True
            started = getattr(turn, "started", None) or self.clock()
            sids = tuple(dict.fromkeys(s for s in (turn.sid, getattr(turn, "canonical_sid", None)) if s))
            if not prompt:
                with self.lock:
                    now = self.clock()
                    self.claims = [c for c in self.claims if now - c[3] < self.CLAIM_SECONDS]
                    self.claims.append((turn.profile, sids, started, now))
            ident = "%s:%s" % (getattr(turn, "id", turn.sid), key)
            self.announce_soon(self.turn_alert(turn.profile, turn.sid, event, fields, ident, started))
        except Exception as exc:
            self.log("push skipped: %s" % type(exc).__name__)

    def turn_alert(self, profile, session, event, fields, ident, started=None):
        kind = EVENT_KINDS[event]
        bot = self._bot(profile)
        text = {"reply": fields.get("output"), "failure": fields.get("error"),
                "approval": fields.get("description") or fields.get("command"),
                "question": fields.get("question")}[kind]
        worked = int(self.clock() - started) if started and kind == "reply" else None
        return Alert(kind, profile, session, chat_key(profile, self._root(profile, session)),
                     self._title(profile, session) or bot, subtitle_for(kind, bot, worked),
                     first_line(text) or FALLBACK[kind], ident, "phone",
                     silent=kind == "reply" and bridge_silence.is_silent(text), asked_at=started)

    def claimed(self, profile, chat, when):
        """Whether `chat` (a chat key) had a turn at `when` that this bridge runs, ran or announced: the watcher then
        leaves that turn's rows in state.db alone, so one reply is never announced twice (and a turn the person
        stopped from the phone is not announced at all). `live_turns()` gives (bot, session ids, started, ended
        or None while running)."""
        with self.lock:
            spans = [(c[0], c[1], c[2], c[3]) for c in self.claims]
        try:
            spans += [(t[0], t[1], t[2], t[3] if len(t) > 3 else None) for t in self.live_turns()]
        except Exception:
            pass
        for p, sids, started, ended in spans:
            if p != profile or when < started - 2 or (ended is not None and when > ended + 5):
                continue
            if any(chat_key(p, self._root(p, s)) == chat for s in sids):
                return True
        return False

    # Delivery.

    def announce_soon(self, alert):
        """Save before advancing the watcher checkpoint. APNs delivery itself is off the caller's thread."""
        if alert.silent:  # Hermes said nothing: no push, and nothing in the local feed either
            self._decided(alert, None, "skipped", "Hermes chose not to reply")
            return
        config = self.config()
        relay_mode = isinstance(config, relay.RelayConfig)
        relay_devices = {r["device_id"] for r in self.devices.push_targets() if r.get("relay")} if relay_mode else set()
        remote = bool(relay_devices) if relay_mode else config is not None
        now = self.clock()
        payload = {name: getattr(alert, name) for name in
                   ("kind", "profile", "session", "chat", "title", "subtitle", "body", "key", "origin", "asked_at")}
        identity = json.dumps([alert.profile, alert.session, alert.key])
        if remote:
            remote_payload = dict(payload, audience=sorted(relay_devices)) if relay_mode else payload
            self.devices.queue_push(identity, json.dumps(remote_payload), True, now, now + EXPIRY[alert.kind])
            self.resume_pending()
            if not relay_mode:
                return
            identity += "/local"
        plans = []
        reading = False
        for grant in self.devices.active():
            device = grant["id"]
            if device in relay_devices:
                continue
            here, visible = self.here(device, now)
            reading |= here and visible == alert.chat
            allowed, reason = decide(alert, self.devices.push_prefs(device), here, None)
            plans.append((device, allowed, reason, here and visible == alert.chat))
        with self.lock:
            quiet = {device: self._quiet_since(alert, self.last_sound.get((alert.chat, device)), now)
                     for device, allowed, _, _ in plans if allowed}
            payload["local_targets"] = quiet
            durable_prompt = relay_mode and alert.kind in TIME_SENSITIVE
            if durable_prompt:
                payload["relay_fallback"] = True
            lifetime = 7 * 86400 if durable_prompt else LOCAL_TTL
            unread = alert.chat if quiet and not reading else None
            if not self.devices.queue_push(identity, json.dumps(payload), False, now, now + lifetime, unread):
                return
            for device, allowed, _, visible in plans:
                if allowed and not visible and not quiet[device]:
                    self.last_sound[(alert.chat, device)] = now
            self._prune_sounds(now)
        for device, allowed, reason, _ in plans:
            if allowed:
                reason = "local feed, quietly" if quiet[device] else "local feed"
            self._decided(alert, {"device_id": device}, "available" if allowed else "suppressed", reason)
        if not plans:
            self._decided(alert, None, "skipped", "no phone is paired")

    def local_events(self, device, after):
        cursor, events = self.devices.local_pushes(after, self.clock())
        prefs = self.devices.push_prefs(device)
        result = []
        for event in events:
            targets = event.pop("local_targets", None)  # older queued events predate per-device decisions
            if prefs.get(KIND_CATEGORY[event["kind"]]) is False or (targets is not None and device not in targets):
                continue
            event.pop("relay_fallback", None)
            event["quiet"] = bool(targets and targets.get(device))
            result.append(event)
        return cursor, result

    @staticmethod
    def _quiet_since(alert, last, now):
        return (alert.asked_at is None and alert.kind in QUIET_KINDS and last is not None
                and 0 <= now - last < FOLLOW_UP_QUIET)

    def _prune_sounds(self, now):
        if len(self.last_sound) > 500:
            self.last_sound = {k: v for k, v in self.last_sound.items() if now - v < FOLLOW_UP_QUIET}

    def resume_pending(self):
        if self.config() is None:
            return
        # SELECT and claim together: another thread may finish a delivery while a caller scans the table.
        with self.lock:
            rows = [row for row in self.devices.pending_pushes(self.clock()) if row[0] not in self.queued]
            self.queued.update(row[0] for row in rows)
        for row in rows:
            if self.inline:
                self._send_queued(*row)
            else:
                self.pool.submit(self._send_queued, *row)

    def _send_queued(self, seq, payload, expires):
        try:
            if self.config() is None or self.clock() >= expires:
                return
            data = json.loads(payload)
            attempts = data.pop("attempts", 0)
            only = data.pop("targets", None)
            audience = data.pop("audience", None)
            retry = []
            try:
                self.announce(Alert(**data), only=only, retry=retry, deadline=expires, **({"audience": audience} if audience else {}))
            except Exception as exc:
                # Planning failed before we know which phones to try. Preserve the original target set.
                self.log("push deferred: %s" % type(exc).__name__)
                retry = only
            if retry is None or retry:
                if audience is not None:
                    data["audience"] = audience
                data["attempts"] = attempts + 1
                if retry is not None:
                    data["targets"] = retry
                self.devices.defer_push(seq, json.dumps(data), self.clock() + min(2 ** min(attempts, 10), 900))
            else:
                self.devices.settle_push(seq)
        finally:
            with self.lock:
                self.queued.discard(seq)

    def announce(self, alert, only=None, retry=None, deadline=None, audience=None):
        """Return [(device id, outcome, reason)]. Queued delivery collects failed targets in retry;
        a failure before targets are known propagates so the queue can reschedule the original scope."""
        try:
            config = self.config()
            if config is None:
                if retry is not None:
                    raise RuntimeError("APNs configuration unavailable")
                return []
            if alert.silent:
                self._decided(alert, None, "skipped", "Hermes chose not to reply")
                return []
            rows = self.devices.push_targets()
            if isinstance(config, relay.RelayConfig):
                rows = [r for r in rows if r.get("relay")]
            if audience is not None:
                rows = [row for row in rows if row["device_id"] in audience]
            if only is not None:
                rows = [row for row in rows if row["device_id"] in only]
            if isinstance(config, relay.RelayConfig) and audience is not None:
                missing = set(audience) - {row["device_id"] for row in rows}
                if only is not None:
                    missing.intersection_update(only)
                now = self.clock()
                for device in self.devices.permitted(missing):
                    here, visible = self.here(device, now)
                    allowed, _ = decide(alert, self.devices.push_prefs(device), here, visible)
                    if allowed:
                        self._relay_fallback(alert, device, quiet=False)
            if not rows:
                self._decided(alert, None, "skipped", "no phone is registered for push")
                return []
            now = self.clock()
            plan = []
            someone_reading = False
            for row in rows:
                here, visible = self.here(row["device_id"], now)
                if here and visible == alert.chat:
                    someone_reading = True
                # Never trust a network heartbeat as proof a modern client is still active. In particular,
                # iOS cannot send an away report when killed. Its notification delegate checks at delivery.
                plan.append((row,) + decide(alert, self.devices.push_prefs(row["device_id"]), here,
                                            None if row["client_filters"] else visible))
            # Only mark the chat unread if at least one phone gets notified and nobody is actively reading it.
            if any(ok for _, ok, _ in plan):
                badge = self.devices.unread(now) if someone_reading or only is not None else self.devices.mark_unread(alert.chat, now)
            else:
                badge = None
            with self.lock:
                self._prune_sounds(now)
                sounded = dict(self.last_sound)
            out = []
            for row, ok, why in plan:
                if not ok:
                    self._decided(alert, row, "suppressed", why)
                    out.append((row["device_id"], "suppressed", why))
                    continue
                # Quiet only for trailing news on this phone (see FOLLOW_UP_QUIET). A retry (`only`) of an alert
                # that never arrived keeps its sound: the person hasn't heard it yet.
                last = sounded.get((alert.chat, row["device_id"]))
                quiet = only is None and self._quiet_since(alert, last, now)
                try:
                    status, reason, dropped, env = self._send(config, row, alert, badge, quiet, deadline=deadline)
                except Exception as exc:
                    if isinstance(config, relay.RelayConfig):
                        self._relay_fallback(alert, row["device_id"], quiet)
                    if retry is None:
                        raise
                    retry.append(row["device_id"])
                    self.log("push deferred for device: %s" % type(exc).__name__)
                    continue
                if isinstance(config, relay.RelayConfig) and status not in (200, 202):
                    self._relay_fallback(alert, row["device_id"], quiet)
                if retry is not None and (status == 202 or _transient(status, reason)):
                    retry.append(row["device_id"])
                if status in (200, 202) and not quiet:
                    with self.lock:
                        self.last_sound[(alert.chat, row["device_id"])] = now
                outcome = "queued" if status == 202 else "delivered" if status == 200 else "dropped" if dropped else "failed"
                detail = "relay accepted" if status == 202 else env if status == 200 else "APNs %s %s" % (status, reason or "")
                if quiet:
                    why += ", quietly: this chat notified %ds ago" % int(now - last)
                self._decided(alert, row, outcome, detail.strip() + " (%s)" % why if status == 200 else detail.strip())
                out.append((row["device_id"], outcome, reason))
            return out
        except Exception as exc:
            if retry is not None:
                raise
            self.log("push failed: %s" % type(exc).__name__)
            return []

    def _relay_fallback(self, alert, device, quiet):
        now = self.clock()
        data = {key: getattr(alert, key) for key in
                ("kind", "profile", "session", "chat", "title", "subtitle", "body", "key", "origin", "asked_at")}
        data["local_targets"] = {device: quiet}
        data["relay_fallback"] = alert.kind in TIME_SENSITIVE
        identity = json.dumps(["relay-fallback", device, alert.profile, alert.session, alert.key])
        lifetime = 7 * 86400 if alert.kind in TIME_SENSITIVE else LOCAL_TTL
        self.devices.queue_push(identity, json.dumps(data), False, now, now + lifetime, alert.chat)

    def _bot(self, profile):
        try:
            return self.title(profile) or profile
        except Exception:  # a bot list that can't be read must not cost the notification
            return profile

    def _title(self, profile, session):
        try:
            return self.chat_title(profile, session)
        except Exception:
            return None

    def test(self, bot="Prometheus"):
        """One test notification to every phone registered for push. [(row, status, reason, dropped)]."""
        config = self.config()
        if config is None:
            return []
        out = []
        for row in self.devices.push_targets():
            if isinstance(config, relay.RelayConfig) and not row.get("relay"):
                continue
            body = json.dumps(test_payload(bot), separators=(",", ":"), ensure_ascii=False)
            status, reason, dropped, _ = self._deliver_one(config, row, body, TEST_COLLAPSE_ID, "push.test", 3600)
            out.append((row, status, reason, dropped))
        return out

    def _post(self, config, env, row, collapse, bearer, body, topic, expires):
        headers = {"authorization": "bearer " + bearer, "apns-topic": topic,
                   "apns-push-type": "alert", "apns-priority": "10", "apns-collapse-id": collapse,
                   "apns-expiration": str(int(self.clock() + expires)), "content-type": "application/json"}
        return self.send(config.url(env, row["token"]), headers, body)

    def _send(self, config, row, alert, badge, quiet=False, deadline=None):
        account = row["account"]
        if not account:
            return 0, "no account", False, ""
        body = json.dumps(alert_payload(alert, account, badge, quiet), separators=(",", ":"), ensure_ascii=False)
        collapse = collapse_id(account, alert.profile, alert.session, alert.key)
        return self._deliver_one(config, row, body, collapse, alert.kind, EXPIRY[alert.kind], deadline=deadline)

    def _deliver_one(self, config, row, body, collapse, label, expires, deadline=None):
        """Send to one phone. Returns (status, reason, dropped, env)."""
        if isinstance(config, relay.RelayConfig):
            ttl = int(deadline - self.clock()) if deadline is not None else expires
            if ttl <= 0:
                return 0, "expired", False, "relay"
            reason = "relay refused"
            try:
                status = relay.send(config.url, json.loads(row["relay"]), json.loads(body),
                                    label in TIME_SENSITIVE, event_id=collapse if label != "push.test" else None,
                                    ttl=min(ttl, expires))
            except urllib.error.HTTPError as error:
                with error:
                    status = error.code
                    is_json = error.headers is not None and error.headers.get_content_type() == "application/json"
                    if status == 403 and not is_json:
                        status = 503
                    if status == 429 and is_json:
                        try:
                            detail = json.loads(error.read(1024))
                        except (OSError, ValueError):
                            detail = None
                        if isinstance(detail, dict) and detail.get("reason") in (
                            "device_daily_limit", "device_urgent_reserve_limit", "queue_daily_limit", "ip_limit"
                        ):
                            reason = detail["reason"]
            except (OSError, ValueError):
                return 0, "transport", False, "relay"
            dropped = status == 403 and self.devices.drop_push_token(row["token"], row["updated"])
            reason = {200: "APNs accepted", 202: "relay queued"}.get(status, reason)
            return status, reason, dropped, "relay"
        topic = row.get("topic") or config.topic
        bearer = self._bearer(config)
        env = row["env"] if row["env"] in HOSTS else "production"
        deadline = deadline if deadline is not None else self.clock() + expires

        def post(where):
            remaining = deadline - self.clock()
            if remaining <= 0:
                return 0, "expired"
            return self._post(config, where, row, collapse, bearer, body, topic, remaining)

        status, reason = post(env)
        if status == 400 and reason == "BadDeviceToken" and config.host is None:
            # A token is only valid in the APNs environment its build was signed for. The phone reports one from
            # its build configuration; a Release build signed for development (or the reverse) gets it wrong.
            other = "sandbox" if env == "production" else "production"
            retry = post(other)
            if retry[0] == 200:
                self.devices.set_push_env(row["token"], other)
                self.log("push token moved to the APNs %s environment" % other)
            env, (status, reason) = other, retry
        self._record(label, env, status, reason)
        if status == 200:
            return status, reason, False, env
        if status == 410 or (status == 400 and reason in DEAD_REASONS):
            # One token per device: a dead one goes, and the app registers its current token at its next launch.
            dropped = self.devices.drop_push_token(row["token"], row["updated"])
            if dropped:
                self.log("push token dropped (APNs %s %s)" % (status, reason))
            return status, reason, dropped, env
        if status == 403 and reason in PROVIDER_REASONS:
            self._rejected(bearer)
            self.log("APNs rejected the provider token: %s (check the key ID, team ID and .p8)" % reason)
        elif reason in TOPIC_REASONS:
            self.log("APNs refused the topic: %s (the app's bundle ID and the key's team must match)" % reason)
        return status, reason, False, env

    def _bearer(self, config):
        now = self.clock()
        ident = (config.key_path, config.key_id, config.team_id)
        with self.lock:
            cached = self.jwt
            if cached and cached[0] == ident:
                age = now - cached[1]
                # A token APNs rejected is replaced, but never sooner than JWT_MIN_INTERVAL after the last one.
                if 0 <= age < JWT_LIFETIME and (not cached[3] or age < JWT_MIN_INTERVAL):
                    return cached[2]
            token = make_jwt(config.key_path, config.key_id, config.team_id, now, self.sign)
            self.jwt = (ident, now, token, False)
            return token

    def _rejected(self, token):
        with self.lock:
            if self.jwt and self.jwt[2] == token:
                self.jwt = self.jwt[:3] + (True,)

    # Records: bridge.log, push/log.jsonl and push/status.json. Never a token, a key or notification text.

    JOURNAL_BYTES = 512 * 1024

    def _decided(self, alert, row, outcome, reason):
        device = (row or {}).get("device_id") or ""
        name = self._device_name(device) if device else ""
        self.log("push %s %s/%s (%s) -> %s: %s, %s" % (alert.kind, alert.profile, alert.session[:24], alert.origin,
                                                      name or "no phone", outcome, reason))
        if not self.journal:
            return
        entry = {"at": round(self.clock(), 3), "kind": alert.kind, "origin": alert.origin, "profile": alert.profile,
                 "session": alert.session, "device": device[:8], "outcome": outcome, "reason": reason}
        try:
            with self.lock:
                self.journal.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                fd = os.open(self.journal, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
                with os.fdopen(fd, "a") as f:
                    f.write(json.dumps(entry, separators=(",", ":")) + "\n")
                if self.journal.stat().st_size > self.JOURNAL_BYTES:
                    lines = self.journal.read_text().splitlines(keepends=True)
                    tmp = self.journal.with_name(self.journal.name + ".tmp")
                    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                    with os.fdopen(fd, "w") as f:
                        f.writelines(lines[len(lines) // 2:])
                    os.replace(tmp, self.journal)
        except OSError:
            pass

    def _device_name(self, device):
        try:
            return next((d["name"] for d in self.devices.active() if d["id"] == device), device[:8])
        except Exception:
            return device[:8]

    def _record(self, event, env, status, reason):
        """Keep the last answer (and the last error) for `--doctor`. Best effort; never raises."""
        if not self.status:
            return
        entry = {"at": int(self.clock()), "event": event, "env": env, "status": status, "reason": reason}
        try:
            with self.lock:
                try:
                    state = json.loads(self.status.read_text())
                    if not isinstance(state, dict):
                        state = {}
                except (OSError, ValueError):
                    state = {}
                state["last"] = entry
                if status != 200:
                    state["last_error"] = entry
                self.status.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                tmp = self.status.with_name(self.status.name + ".tmp")
                fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                with os.fdopen(fd, "w") as f:
                    json.dump(state, f)
                os.replace(tmp, self.status)
        except OSError:
            pass


def recent_decisions(path, limit=30):
    """The newest entries of the decision journal, oldest first. Read-only; for `--push-log`."""
    try:
        lines = Path(path).read_text().splitlines()[-limit:]
    except OSError:
        return []
    out = []
    for line in lines:
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if isinstance(entry, dict):
            out.append(entry)
    return out


def last_result(path):
    """The status file `Pusher` keeps, or None. Read-only; for `--doctor`."""
    try:
        state = json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return None
    return state if isinstance(state, dict) else None
