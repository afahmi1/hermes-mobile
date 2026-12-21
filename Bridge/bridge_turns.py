"""Turn engine: drives chats through the gateway's canonical session protocol, the same one the Hermes
desktop app speaks (JSON-RPC over the gateway's /api/ws, authenticated with a same-user ticket from the
private control socket via Hermes's own ``hermes_cli.gateway_client``; no password, no API key).

Why not the API server's /v1/runs: under the gateway's session authority an API run may only bind to an
``api_server``-sourced session (``gateway/session_api.py``), so desktop, iMessage and terminal chats can't
be continued that way, and API sessions carry stored per-run settings that override per-turn reasoning.

Model / provider / effort switching is what the desktop does: ``session.mutate`` (operations ``model``
and ``reasoning``) persists the pick on the session in state.db, so every device sees it. The same pick
also rides the turn as ``model_override`` (the CLI's ``/model --once`` path), so the turn runs on it even
for session types that keep their own routing. The phone re-sends a chat's pick with every message; the
part that equals the chat's own setting is neither re-applied nor re-sent (see ``_prepare_pick``).

Each turn runs on its own connection held by this process, so the phone can lock, lose signal or close
the app; the turn keeps going and the phone re-attaches to the buffered event log by sequence number.
"""
from __future__ import annotations

import asyncio
import concurrent.futures
import hashlib
import inspect
import functools
import bridge_lane
import bridge_model_guard
import bridge_receipts
import bridge_media
import bridge_digest
import bridge_media_plan
import bridge_phone_context as phone_context
import json
import os
import sys
from collections import OrderedDict, deque
import threading
import time
import uuid
import weakref
import sqlite3
from contextlib import asynccontextmanager, closing
from pathlib import Path

LOOP = asyncio.new_event_loop()
threading.Thread(target=LOOP.run_forever, name="turn-loop", daemon=True).start()
TURNS: dict[str, "Turn"] = {}
TURNS_LOCK = threading.Lock()
EFFORTS = {"none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"}


def run(coro, timeout=60, cancel=False):
    """Run `coro` on the turn loop and wait up to `timeout`. A timed-out wait leaves the coroutine running (an
    admission or slash command may still land); `cancel` is for reads, whose answer nobody waits for any more:
    without it every timed-out queue poll kept its own gateway connection open on the loop."""
    future = asyncio.run_coroutine_threadsafe(coro, LOOP)
    try:
        return future.result(timeout)
    except concurrent.futures.TimeoutError:  # the builtin TimeoutError on Python 3.11+
        if cancel:
            future.cancel()
        raise


class TurnError(Exception):
    def __init__(self, message, code=400):
        super().__init__(message)
        self.code = code


def _endpoint(home: Path):
    """The served gateway endpoint for a profile home. Read-only discovery: never starts a gateway."""
    from hermes_cli.gateway_runtime import attachable, discover_gateway_endpoint
    d = discover_gateway_endpoint(home)
    if not attachable(d):
        raise TurnError("The Hermes gateway for this bot is %s%s." % (d.state, f" ({d.reason_code})" if d.reason_code else ""), 503)
    return d.endpoint


@asynccontextmanager
async def connect(home: Path):
    from hermes_cli.gateway_client import connect_gateway
    ep = await asyncio.to_thread(_endpoint, home)
    # Older Hermes clients own their WebSocket frame limit internally.
    options = {"max_size": 64 * 1024 * 1024} if "max_size" in inspect.signature(connect_gateway).parameters else {}
    async with connect_gateway(endpoint=ep, **options) as c:
        yield c


# Hermes refuses with a bare reason code. The phone shows a sentence that says what happened and what to do,
# with the code kept in brackets at the end (callers match on it, and it is what to search the logs for).
_REFUSAL_TEXT = {
    "invalid_params": "Hermes rejected this request as malformed.",
    "permission_denied": "Hermes refused this request from the phone's bridge.",
    "session_busy": "Hermes is still replying in this chat. Try again when it finishes.",
    "session_not_found": "Hermes can't find this chat any more. Refresh the chat list.",
    "revision_conflict": "This chat changed on your Mac a moment ago. Try again.",
    "runtime_draining": "Hermes is restarting. Try again in a few seconds.",
    "runtime_retired": "Hermes is restarting. Try again in a few seconds.",
    "storage_unavailable": "Hermes can't reach its chat storage right now. Try again shortly.",
    "profile_mismatch": "This chat belongs to a different bot than the one asked.",
    "admission_conflict": "Hermes already took a different message with this ID.",
    "unknown_method": "This Hermes version doesn't support that action. Update Hermes on your Mac.",
    "model_resolution_failed": "Hermes couldn't switch to that model right now. Its plan may be out of quota "
                               "or signed out; the chat keeps its current model.",
}


def refusal_text(method, reason, params=None, data=None):
    """A readable sentence for a gateway refusal; unknown codes still say which action failed."""
    reason = str(reason)
    if method == "prompt.submit" and reason == "invalid_params" and (params or {}).get("attachments"):
        text = ("Hermes refused the attached photos. It takes at most %d per message and %d MB in all, each a "
                "PNG, JPEG, GIF or WebP file in its own image folder. Send them again; if it keeps happening, run "
                "the bridge doctor on your Mac." % (bridge_media.native_image_limit(),
                                                    bridge_media.message_limit() // (1024 * 1024)))
    else:
        text = _REFUSAL_TEXT.get(reason) or "Hermes refused this request."
    detail = ", ".join("%s: %s" % (k, data[k]) for k in ("field", "detail") if isinstance(data, dict) and data.get(k))
    return "%s (%s: %s%s)" % (text, method, reason, "; " + detail if detail else "")


async def _rpc(c, method, **params):
    from hermes_cli.gateway_client import GatewayRPCError
    try:
        return await c.rpc(method, **params)
    except GatewayRPCError as e:
        raise TurnError(refusal_text(method, e, params, getattr(e, "data", None)),
                        409 if str(e) in ("session_busy", "revision_conflict") else 400)


@functools.lru_cache(maxsize=1)
def _resume_options():
    try:
        from tui_gateway.contracts.canonical_sessions import CanonicalResumeParams
        return {"omit_messages": True} if "omit_messages" in CanonicalResumeParams.__annotations__ else {}
    except ImportError:
        return {}


async def _resume(c, sid):
    # The phone already pages the transcript. Controls and send need only the session metadata.
    return await _rpc(c, "session.resume", session_id=sid, **_resume_options())


async def _mutate(c, sid, operation, payload):
    """One fenced session mutation. A guarded model (cost or capability warning) comes back as
    confirmation_required with Hermes's warning by default. Only the explicit picker confirmation
    may retry with the confirmation token. A revision conflict
    (another device changed the chat at the same moment) is re-read and retried once."""
    for attempt in (1, 2):
        try:
            snap = await _resume(c, sid)
        except TimeoutError:
            await asyncio.sleep(0.3)
            snap = await _resume(c, sid)
        fence = dict(session_id=sid, operation=operation, expected_revision=snap["revision"],
                     expected_generation=snap["execution_generation"])
        try:
            request = dict(request_id=uuid.uuid4().hex, payload=payload, **fence)
            try:
                res = await _rpc(c, "session.mutate", **request) or {}
            except TimeoutError:
                # A lost acknowledgement can hide a write. Replay the identical receipt and fences.
                await asyncio.sleep(0.3)
                res = await _rpc(c, "session.mutate", **request) or {}
            if res.get("status") == "confirmation_required":
                return await asyncio.to_thread(bridge_model_guard.confirmation, res)
            return res
        except TurnError as exc:
            if attempt == 1 and "revision_conflict" in str(exc):
                continue
            raise
    raise TurnError("This chat changed on another device. Try the model change again.", 409)


def clean_choice(choice: dict | None) -> dict:
    choice = choice or {}
    out = {}
    if isinstance(choice.get("model"), str) and choice["model"].strip():
        out["model"] = choice["model"].strip()[:200]
    if isinstance(choice.get("provider"), str) and choice["provider"].strip():
        out["provider"] = choice["provider"].strip()[:80]
    eff = str(choice.get("effort") or "").strip().lower()
    if eff in EFFORTS:
        out["effort"] = eff
    # Back to the bot's own setting (the desktop's "/model reset" and "/reasoning reset").
    if choice.get("reset_model") is True and "model" not in out:
        out["reset_model"] = True
    if choice.get("reset_effort") is True and "effort" not in out:
        out["reset_effort"] = True
    return out


def _admission_runtime(choice):
    """Freeze the selected route on this admission, including a queued turn."""
    if not choice.get("model"):
        return {}
    return {"model_override": {key: choice[field] for key, field in (
        ("model", "model"), ("provider", "provider"), ("reasoning", "effort")) if choice.get(field)}}


POLICY_KEY = "gateway.local_policy.v1:"  # Hermes's per-chat route record in state.db (what session.mutate writes)


def _session_setting(home, *sids):
    """The route a chat runs by its own setting, ``{"model", "provider", "effort"}``, as Hermes last committed
    it (a ``session.mutate`` pick, else the route frozen at creation), read-only from the profile's state.db.
    ``effort`` is None when a per-model default may override it. None when only Hermes can tell: no local
    policy (a messaging chat), a chat that follows its profile's current default, or an unreadable store."""
    try:
        uri = (Path(home) / "state.db").resolve().as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True, timeout=0.5)) as db:
            row = None
            for sid in dict.fromkeys(s for s in sids if s):
                row = db.execute("SELECT value FROM state_meta WHERE key=?", (POLICY_KEY + sid,)).fetchone()
                if row:
                    break
        policy = (json.loads(row[0]) or {}).get("policy") if row else None
        if not isinstance(policy, dict):
            return None
        config = json.loads(policy.get("config_json") or "{}")
        request = json.loads(policy.get("request_json") or "{}")
        block = config.get("model") if isinstance(config.get("model"), dict) else {}
        model = str(policy.get("model") or block.get("default") or "").strip()
        follows = (request.get("follow_profile_config") is True or config.get("follow_adopted") is True
                   or (policy.get("source") == "bot_room" and not policy.get("ignore_user_config")))
        if not model or follows:
            return None
        agent = config.get("agent") if isinstance(config.get("agent"), dict) else {}
        effort = str(agent.get("reasoning_effort") or "").strip().lower()
        return {"model": model, "provider": str(block.get("provider") or "").strip(),
                "effort": effort if effort and not agent.get("reasoning_overrides") else None}
    except (OSError, ValueError, TypeError, AttributeError, sqlite3.Error):
        return None


def _real_change(choice, setting):
    """The part of a pick that changes what the chat runs. The phone re-sends a chat's pick with every message,
    so a pick usually equals the chat's own setting; those fields change nothing and are left out. With no
    known setting the whole pick stands."""
    out = dict(choice)
    if not setting:
        return out
    same_provider = not out.get("provider") or out["provider"].lower() == (setting.get("provider") or "").lower()
    if out.get("model") and out["model"] == setting.get("model") and same_provider:
        out.pop("model")
        out.pop("provider", None)
    if out.get("effort") and out["effort"] == setting.get("effort"):
        out.pop("effort")
    return out


def _unresolvable(exc):
    """Hermes couldn't resolve the picked model's route right now. ``session.mutate`` resolves a model's
    credentials afresh, so this also covers a plan in a quota cooldown (the turn itself would fall back)."""
    return isinstance(exc, TurnError) and "model_resolution_failed" in str(exc)


async def _prepare_pick(c, turn):
    """Put the phone's pick on the chat before its turn and freeze the turn's route in ``turn.runtime``.

    A pick equal to the chat's own setting is not re-applied: while the plan behind it is in a quota cooldown,
    Hermes refuses even the chat's current model with ``model_resolution_failed``. A real change Hermes can't
    resolve right now doesn't block the message either: it goes out on the chat's current setting with a quiet
    note, and the phone's next send tries the pick again."""
    setting = await asyncio.to_thread(_session_setting, turn.home, turn.canonical_sid, turn.sid)
    print("pick %s: turn %s asks %s (chat runs %s)%s" % (turn.sid[:24], turn.id[-8:], (turn.choice or {}).get("model") or "-",
          (setting or {}).get("model") or "-", " -> newer picker choice wins" if picked_after(turn) else ""),
          file=sys.stderr, flush=True)
    if picked_after(turn):
        # Switched in the picker after this message was queued: the newer pick (already on the chat, or deferred
        # until now) wins. Re-applying this message's older pick is what kept turning Fable back into Opus.
        turn.runtime = {}
        return {}
    change = _real_change(turn.choice, setting)
    try:
        applied = await _apply(c, turn.sid, change) if change else {}
    except TurnError as exc:
        if not change.get("model") or not _unresolvable(exc):
            raise
        turn.runtime = {}
        print("Kept %s/%s on its own model: %s is unresolvable right now (model_resolution_failed)"
              % (turn.profile, turn.sid[:24], change["model"][:80]), file=sys.stderr, flush=True)
        turn.push("notice", text="Hermes couldn't switch to %s right now, so this reply uses the chat's current "
                  "model." % change["model"][:80])
        return {}
    if (applied.get("model") or {}).get("status") == "deferred":
        # The current reply owns the session. An admission override here would
        # bypass the decision the gateway only issues at its claim boundary.
        key = str(turn.home), turn.sid
        if key not in _RUNTIME_WATCH:
            _RUNTIME_STATE.pop(key, None)
            _recover_runtime(turn.home, turn.sid, turn.choice, turn.profile)
        watcher = _RUNTIME_WATCH.get(key)
        if watcher:
            try:
                await asyncio.shield(watcher)
            except asyncio.CancelledError:
                if not watcher.cancelled():
                    raise
        state = runtime_state(turn.home, turn.sid)
        if state.get("confirmation"):
            applied = {"model": state["confirmation"]}
        else:
            turn.runtime = {}
            return applied
    if (applied.get("model") or {}).get("status") == "confirmation_required":
        guard = applied["model"]
        key = str(turn.home), turn.sid
        waiting = asyncio.get_running_loop().create_future()
        if not guard.get("token"):
            raise TurnError("Hermes couldn't confirm this model switch. Refresh the chat and try again.", 409)
        _WAITING_SEND[key] = (guard["token"], waiting, turn)
        _RUNTIME_STATE[key] = {"pending": turn.choice, "confirmation": guard}
        turn.push("runtime.confirmation", choice=turn.choice, guard=guard)
        try:
            switched = await waiting
        finally:
            entry = _WAITING_SEND.get(key)
            if entry and entry[1] is waiting:
                _WAITING_SEND.pop(key, None)
                if (_RUNTIME_STATE.get(key, {}).get("confirmation") or {}).get("token") == entry[0]:
                    _RUNTIME_STATE.pop(key, None)
        # The decision has already committed the setting, or kept the existing one.
        turn.runtime = {}
        return {"model": {"status": "applied"}} if switched else {}
    # A committed switch also rides the admission, as before; an unchanged model needs no override.
    turn.runtime = _admission_runtime(turn.choice) if change.get("model") else {}
    return applied


async def _apply(c, sid, choice: dict, confirmation=None) -> dict:
    applied = {}
    if choice.get("model"):
        payload = {"model": choice["model"], **({"provider": choice["provider"]} if choice.get("provider") else {})}
        if choice.get("effort"):
            # The gateway commits (or defers) a model plus reasoning as one fenced mutation.
            payload["reasoning"] = choice["effort"]
        if isinstance(confirmation, str) and confirmation:
            payload["confirm"] = confirmation
        applied["model"] = await _mutate(c, sid, "model", payload)
        if applied["model"].get("status") == "confirmation_required":
            return applied  # nothing written; the effort rides the confirmed retry
    elif choice.get("reset_model"):
        payload = {"model": "reset"}
        if isinstance(confirmation, str) and confirmation:
            payload["confirm"] = confirmation
        applied["model"] = await _mutate(c, sid, "model", payload)
        if applied["model"].get("status") == "confirmation_required":
            return applied
    if choice.get("effort") and not choice.get("model"):
        applied["reasoning"] = await _mutate(c, sid, "reasoning", {"effort": choice["effort"]})
    elif choice.get("reset_effort"):
        applied["reasoning"] = await _mutate(c, sid, "reasoning", {"effort": None})
    return applied


# ---------- one-shot operations ----------

@functools.lru_cache(maxsize=1)
def _supports_create_id():
    try:
        from tui_gateway.contracts.canonical_sessions import CanonicalCreateParams
        return "request_id" in CanonicalCreateParams.__annotations__
    except ImportError:
        return False


def _created_draft(home, request_id, title):
    """Read the native creation receipt left behind when the WebSocket reply is lost."""
    try:
        from gateway.owner_identity import host_owner_subject
        try:
            # Hermes moved its state keys into the persistence package with the old session store's removal.
            from persistence.sqlite._state.keys import local_identity
            from persistence.sqlite.conversation._store.local import POLICY_PREFIX
        except ImportError:
            from hermes_state_keys import local_identity
            from hermes_state_local import POLICY_PREFIX
        from hermes_cli.gateway_runtime import gateway_profile_home
        profile_id = str(gateway_profile_home(home))
        subject = host_owner_subject()
        sid = local_identity(profile_id, subject, request_id)
        uri = (Path(home) / "state.db").resolve().as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True, timeout=0.1)) as db:
            row = db.execute("""
                SELECT 1 FROM state_meta r JOIN sessions s ON s.id = ?
                WHERE r.key = ? AND json_extract(r.value, '$.policy.source') = 'gui'
                AND (? IS NULL OR s.title = ?)
                AND json_extract(r.value, '$.session_id') = s.id
                AND json_extract(r.value, '$.request_id') = ?
                AND json_extract(r.value, '$.profile_id') = ?
                AND json_extract(r.value, '$.principal_id') = ?
                """, (sid, POLICY_PREFIX + sid, title, title, request_id, profile_id, subject)).fetchone()
        return {"session_id": sid, "stored_session_id": sid} if row else None
    except (ImportError, OSError, ValueError, sqlite3.Error):
        # Remote-only and older installs keep using the canonical gateway RPC.
        return None


async def _create(home, profile, title, request_id=None, cwd=None):
    params = {"source": "gui"}
    if cwd:
        params["cwd"] = cwd  # a chat started in a Hermes project runs in that project's folder
    if title:
        params["title"] = title[:120]
    key = None
    if request_id is not None and _supports_create_id():
        try:
            key = uuid.UUID(str(request_id)).hex
        except ValueError:
            raise TurnError("Invalid draft ID.") from None
        params["request_id"] = key
        previous = await asyncio.to_thread(_created_draft, home, key, params.get("title"))
        if previous:
            return previous
    try:
        async with connect(home) as c:
            created = await _rpc(c, "session.create", **params)
    except Exception as exc:
        # Only transport failures can hide an acknowledged creation. Preserve RPC refusals.
        if key and (isinstance(exc, OSError) or isinstance(exc.__cause__, OSError)):
            previous = await asyncio.to_thread(_created_draft, home, key, params.get("title"))
            if previous:
                return previous
        raise
    sid = created.get("session_id") or created.get("stored_session_id")
    if not sid:
        raise TurnError("session.create returned no session id", 502)
    out = {"session_id": sid}
    if created.get("stored_session_id"):
        out["stored_session_id"] = created["stored_session_id"]
    return out


def create_session(home, profile, title=None, request_id=None, cwd=None):
    return run(_create(home, profile, title, request_id, cwd))


# Only the task for the latest pick can announce it. The gateway retains its own
# durable deferred slot and re-emits unanswered confirmations on session.resume.
_WAITING_SEND = {}
_RUNTIME_WATCH = {}
_RUNTIME_STATE = {}
RUNTIME_NOTIFY = None


def _slot(home, sid):
    """Read Hermes's durable pick without ever exposing its internal actor or receipt."""
    try:
        uri = (Path(home) / "state.db").resolve().as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True, timeout=0.2)) as db:
            row = db.execute("SELECT value FROM state_meta WHERE key=?",
                             ("gateway.deferred_pick.v1." + sid,)).fetchone()
        return json.loads(row[0]) if row else {}
    except (ValueError, OSError, sqlite3.Error):
        return None


def _recover_runtime(home, sid, choice, profile):
    key = str(home), sid
    if key not in _RUNTIME_WATCH and key not in _RUNTIME_STATE:
        _RUNTIME_STATE[key] = {"pending": choice}
        _RUNTIME_WATCH[key] = asyncio.create_task(_observe_runtime(home, sid, choice, "ask", 0, profile))


def runtime_state(home, sid, profile=None):
    key = str(home), sid
    state = _RUNTIME_STATE.get(key)
    if state is not None or not profile:
        return dict(state or {})
    slot = _slot(home, sid) or {}
    payload = slot.get("payload") or {}
    if payload.get("model"):
        choice = clean_choice({**payload, "effort": payload.get("reasoning")})
        LOOP.call_soon_threadsafe(_recover_runtime, home, sid, choice, profile)
        return {"pending": choice}
    return {}


async def _present_runtime(home, sid, choice, guard, profile):
    _RUNTIME_STATE[(str(home), sid)] = {"pending": choice, "confirmation": guard}
    with TURNS_LOCK:
        live = [t for t in TURNS.values() if t.profile == profile and t.sid == sid and not t.done]
    for turn in live:
        turn.push("runtime.confirmation", choice=choice, guard=guard)
    if RUNTIME_NOTIFY and profile and not any(any(t.watchers.values()) for t in live):
        await asyncio.to_thread(RUNTIME_NOTIFY, profile, sid, guard)


async def _observe_runtime(home, sid, choice, mode, limit, profile):
    key = str(home), sid
    try:
        while True:
            try:
                async with connect(home) as c:
                    snap = await _resume(c, sid)
                    canonical = snap.get("session_id") or sid
                    while True:
                        try:
                            frame = await asyncio.wait_for(c.events.get(), 5)
                        except asyncio.TimeoutError:
                            setting = await asyncio.to_thread(_session_setting, home, canonical, sid)
                            if setting and not _real_change(choice, setting):
                                _RUNTIME_STATE.pop(key, None)
                                return
                            if await asyncio.to_thread(_slot, home, canonical) == {}:
                                _RUNTIME_STATE[key] = {"notice": "The pending switch ended. This chat kept its current model."}
                                return
                            continue
                        if isinstance(frame, BaseException):
                            raise ConnectionError("Gateway disconnected")
                        event = frame.get("params") or {}
                        if event.get("session_id") != canonical or event.get("type") != "session.updated":
                            continue
                        result = event.get("payload") or {}
                        # The gateway can resolve a requested model/provider alias to a different spelling.
                        requested = result.get("payload") or {}
                        if (requested.get("model") or result.get("target_model")) != choice.get("model"):
                            continue
                        provider = requested.get("provider") if requested else result.get("target_provider")
                        if choice.get("provider") and provider not in (None, choice["provider"]):
                            continue
                        if result.get("status") == "refused":
                            _RUNTIME_STATE[key] = {"notice": "Hermes could not switch. This chat kept its current model."}
                            return
                        if result.get("status") != "confirmation_required":
                            continue
                        guard = await asyncio.to_thread(bridge_model_guard.confirmation, result)
                        if bridge_model_guard.automatic(guard, mode, limit):
                            applied = await _apply(c, sid, choice, confirmation=guard["token"])
                            next_guard = applied.get("model") or {}
                            if next_guard.get("status") == "confirmation_required":
                                guard = next_guard
                            elif next_guard.get("status") == "deferred":
                                continue
                            else:
                                _RUNTIME_STATE[key] = {"notice": bridge_model_guard.notice(guard)}
                                return
                        await _present_runtime(home, sid, choice, guard, profile)
                        return
            except (OSError, ValueError, TurnError):
                await asyncio.sleep(2)
    finally:
        if _RUNTIME_WATCH.get(key) is asyncio.current_task():
            _RUNTIME_WATCH.pop(key, None)


async def _set_runtime(home, sid, choice, confirmation, mode="ask", limit=0.5, profile=None):
    change = _real_change(choice, await asyncio.to_thread(_session_setting, home, sid))
    key = str(home), sid
    previous = (_RUNTIME_STATE.get(key) or {}).get("pending")
    if previous and choice.get("model") and _real_change(choice, previous).get("model"):
        # Selecting the running model again supersedes an older deferred pick even
        # though it matches the committed policy.
        change = choice
    if not change:
        waiting = _WAITING_SEND.get(key)
        if waiting and confirmation == waiting[0] and not waiting[1].done():
            waiting[1].set_result(True)
        return {}  # already committed, including by another device
    from hermes_cli.gateway_client import GatewayUnavailableError
    for delay in (0, 0.3, 1.0):
        connected = False
        if delay:
            await asyncio.sleep(delay)
        try:
            async with connect(home) as c:
                connected = True
                applied = await _apply(c, sid, change, confirmation=confirmation)
                model = applied.get("model") or {}
                if model.get("status") == "confirmation_required" and bridge_model_guard.automatic(model, mode, limit):
                    applied = await _apply(c, sid, change, confirmation=model["token"])
                    if (applied.get("model") or {}).get("status") not in ("deferred", "confirmation_required"):
                        applied["model"]["notice"] = bridge_model_guard.notice(model)
                model = applied.get("model") or {}
                waiting = _WAITING_SEND.get(key)
                if model.get("status") == "confirmation_required":
                    if waiting and model.get("token"):
                        _WAITING_SEND[key] = (model["token"], waiting[1], waiting[2])
                        _RUNTIME_STATE[key] = {"pending": choice, "confirmation": model}
                elif model:
                    if waiting and not waiting[1].done():
                        waiting[1].set_result(confirmation == waiting[0] and model.get("status") != "deferred")
                    prior = _RUNTIME_WATCH.pop(key, None)
                    if prior:
                        prior.cancel()
                    _RUNTIME_STATE.pop(key, None)
                    if model.get("status") == "deferred":
                        _RUNTIME_STATE[key] = {"pending": choice}
                        _RUNTIME_WATCH[key] = asyncio.create_task(_observe_runtime(home, sid, choice, mode, limit, profile))
                return applied
        except TurnError as exc:
            if change.get("model") and _unresolvable(exc):
                return {"model": {"status": "next_send"}}
            if delay == 1.0 or exc.code != 503:
                raise
        except (TimeoutError, ConnectionError, GatewayUnavailableError):
            # Before opening the socket no mutation could have landed. Once connected,
            # ambiguous mutation timeouts are retried inside _mutate with the same id.
            if connected or delay == 1.0:
                raise TurnError("Hermes is still busy. Check the current model and try again.", 503)


# (home, chat) -> when the person last changed the chat's model or effort from the picker. A message queued
# before that carries the old pick; re-applying it when its turn starts silently undid the switch.
_PICKED_AT: dict = {}


def picked_after(turn) -> bool:
    return _PICKED_AT.get((str(turn.home), turn.sid), 0) > turn.started


async def _keep_current(home, sid, token):
    key = str(home), sid
    state = _RUNTIME_STATE.get(key, {})
    if not token or (state.get("confirmation") or {}).get("token") != token:
        raise TurnError("This model choice changed. Refresh the chat.", 409)
    waiting = _WAITING_SEND.get(key)
    if waiting and waiting[0] == token and not waiting[1].done():
        waiting[1].set_result(False)
    # The gateway keeps a declined slot until another pick supersedes it.
    # Suppress this same ask on subsequent reads of the chat.
    _RUNTIME_STATE[key] = {"notice": "Kept the current model."}
    return {}


def set_runtime(home, sid, choice, profile=None):
    """Change a chat's model/effort from the picker. A guarded model is not applied until the phone shows
    Hermes's warning and the person confirms (`confirm: true` on the retry)."""
    confirmation = choice.get("confirmation_token") if isinstance(choice, dict) and choice.get("confirm") is True else None
    if choice.get("keep_current") is True:
        return run(_keep_current(home, sid, choice.get("confirmation_token")))
    mode, limit = choice.get("context_mode", "ask"), choice.get("context_limit", 0.5)
    choice = clean_choice(choice)
    if not choice:
        raise TurnError("Nothing to change.")
    out = run(_set_runtime(home, sid, choice, confirmation, mode, limit, profile))
    status = (out.get("model") or {}).get("status") if isinstance(out, dict) else None
    if status != "confirmation_required":
        _PICKED_AT[(str(home), sid)] = time.time()
    # Which model was asked for and what Hermes did with it (applied / deferred until the reply ends /
    # confirmation_required / next_send). Without this a switch that didn't stick left no trace.
    print("runtime %s: asked %s/%s effort=%s -> %s" % (sid[:24], choice.get("provider") or "-", choice.get("model") or "-",
          choice.get("effort") or "-", status or ("no change" if not out else "applied")), file=sys.stderr, flush=True)
    return out


async def _branch(home, sid, message_id, title):
    """Hermes's own branch (the desktop's "Branch from here"): a new chat with this one's history through
    `message_id` (an assistant message brings its tool results), nested under this chat on every device."""
    # Hermes branches only from a live row. A message in a part it has since compressed (active=0, still shown on
    # the phone) branches from where the compressed part resumes: its summary carries everything up to there.
    through, compressed = await asyncio.to_thread(_live_boundary, home, sid, message_id)
    payload = {"through_message_id": through}
    if title:
        payload["title"] = title
    async with connect(home) as c:
        try:
            res = await _mutate(c, sid, "branch", payload)
        except TurnError as exc:
            text = str(exc)
            if "invalid_params" in text:
                raise TurnError("That message isn't saved in this chat yet, so it can't be branched from. "
                                "Reload the chat and try again.", 400)
            if "already in use" in text or "request_failed" in text and title:
                raise TurnError("Another chat already has that name. Pick a different one.", 409)
            if "session_busy" in text or "require_idle" in text or "busy" in text:
                raise TurnError("Hermes is replying in this chat. Branch once the reply finishes.", 409)
            raise
    child = res.get("branched_session_id") or res.get("session_id")
    if not isinstance(child, str) or not child:
        raise TurnError("Hermes didn't say which chat the branch became. Check the chat list.", 502)
    return {"session_id": child, "parent_session_id": sid, "copied_messages": res.get("copied_messages"),
            "title": res.get("title") or _session_title(home, child), "compressed": compressed}


def _live_boundary(home, sid, message_id):
    """(row to branch through, whether the asked-for message was in a compressed part)."""
    try:
        import sqlite3
        con = sqlite3.connect(Path(home, "state.db").resolve().as_uri() + "?mode=ro", uri=True, timeout=5)
        try:
            row = con.execute("SELECT active FROM messages WHERE id=? AND session_id=?", (message_id, sid)).fetchone()
            if row is None or row[0]:
                return message_id, False
            nxt = con.execute("SELECT MIN(id) FROM messages WHERE session_id=? AND active=1 AND id>?",
                              (sid, message_id)).fetchone()
        finally:
            con.close()
        return (nxt[0], True) if nxt and nxt[0] else (message_id, False)
    except Exception:
        return message_id, False


def _session_title(home, sid):
    try:
        import sqlite3
        con = sqlite3.connect(Path(home, "state.db").resolve().as_uri() + "?mode=ro", uri=True, timeout=5)
        try:
            row = con.execute("SELECT title FROM sessions WHERE id=?", (sid,)).fetchone()
        finally:
            con.close()
        return row[0] if row and row[0] else None
    except Exception:
        return None


def branch(home, sid, message_id, title=None):
    """Branch a chat at one stored message. `message_id`: the messages.id the phone already has (ChatItem.id)."""
    if type(message_id) is not int or not 0 < message_id < 2 ** 63:
        raise TurnError("Bad message id.")
    title = title.strip()[:120] if isinstance(title, str) and title.strip() else None
    return run(_branch(home, sid, message_id, title))


async def _interrupt(turn):
    """Stop a turn. session.interrupt is generation-fenced; a turn still queued is cancelled instead."""
    lane_run = getattr(turn, "lane_run", None)
    if lane_run is not None:
        status = lane_run.stop()  # a fast voice-lane reply still owns the turn: it ends cancelled, nothing recorded
        if status is not None:
            return {"status": status}
    waiting = _WAITING_SEND.get((str(turn.home), turn.sid))
    if not turn.admission and waiting and waiting[2] is turn and not waiting[1].done():
        turn.stop_requested = True
        waiting[1].set_result(False)
        return {"status": "cancelled"}
    if not turn.admission and turn.preparing:
        turn.stop_requested = True  # nothing was submitted: _prepare_media ends the turn as cancelled
        return {"status": "cancelled"}
    if not turn.admission:
        raise TurnError("Hermes is still confirming this send. Try Stop again once it starts.", 409)

    async def go(c):
        snap = await _resume(c, turn.canonical_sid)
        row = next((r for r in snap.get("pending") or [] if r.get("admission_id") == turn.admission), {})
        if row.get("status") == "queued":
            return await _rpc(c, "prompt.cancel", session_id=turn.canonical_sid, admission_id=turn.admission)
        gen = turn.generation
        if gen is None and row.get("status") == "started":
            gen = row.get("execution_generation")
        if gen is None:
            raise TurnError("This reply has no confirmed execution to stop. Refresh the conversation.", 409)
        return await _rpc(c, "session.interrupt", session_id=turn.canonical_sid, execution_generation=gen)
    if turn.client is not None:
        return await go(turn.client)
    async with connect(turn.home) as c:
        return await go(c)


async def _approve(turn, choice, prompt_id, generation):
    async def go(c):
        res = await _rpc(c, "approval.respond", session_id=turn.canonical_sid, execution_generation=generation,
                         prompt_id=prompt_id, choice=choice)
        turn.push("approval.resolved", request_id=prompt_id, choice=choice)
        return res
    if turn.client is not None:
        return await go(turn.client)
    async with connect(turn.home) as c:
        await _resume(c, turn.canonical_sid)
        return await go(c)


# ---------- live turns ----------

# Per-turn SSE history. All readers share the immutable wire representation.
REPLAY_BYTES = 2 * 1024 * 1024
REPLAY_SECONDS = 600
REPLAY_BATCH_BYTES = 64 * 1024
REPLAY_BATCH_FRAMES = 128
_SSE_ENCODER = json.JSONEncoder(separators=(",", ":"))


# Set by the bridge: called outside the turn's lock for events the phone may need a push for
# (bridge_push.TURN_EVENTS: outcomes, approvals and Hermes's questions, which wait on the person too).
PUSH_EVENTS = ("run.completed", "run.failed", "approval.request", "clarify.request")
EVENT_HOOK = None
VOICE_HOOK = None  # enqueue-only, distinct from the shared notification pool
# The hook reads bot names, chat titles and the device registry from disk. Turn.push runs on the turn loop,
# which every chat's gateway work shares: a hook that blocked there once froze the loop right after
# `run.completed`, so the turn never finished, every stop/queue/steer timed out, and phones kept following a
# turn whose own history said it had ended. Hooks run here instead, one at a time so a chat's alerts stay in
# order. A stuck hook now delays later notifications; it can never hold a turn open.
_HOOKS = concurrent.futures.ThreadPoolExecutor(max_workers=1, thread_name_prefix="turn-hooks")


def _run_hook(turn, name, fields):
    hook = EVENT_HOOK
    if hook is None:
        return
    try:
        hook(turn, name, fields)
    except Exception:
        pass  # a push problem must never disturb the turn


# Live Activity updates (bridge_live_activity): the step a turn is on, sent while the phone's app is suspended. Same
# hook thread as the alerts, so a slow APNs answer never touches the turn loop.
ACTIVITY_EVENTS = frozenset(("run.started", "status", "reasoning.delta", "tool.started", "tool.completed", "subagent",
                             "approval.request", "approval.resolved", "clarify.request", "clarify.resolved",
                             "run.completed", "run.failed", "run.cancelled"))
ACTIVITY_HOOK = None


def _run_activity_hook(turn, name, fields):
    hook = ACTIVITY_HOOK
    if hook is None:
        return
    try:
        hook(turn, name, fields)
    except Exception:
        pass  # a Live Activity problem must never disturb the turn


def _sse(event):
    payload = _SSE_ENCODER.encode(event).encode()
    return b"id: %d\ndata: " % event["seq"] + payload + b"\n\n"


class Turn:
    def __init__(self, profile, home, sid, text, choice, workspace=None):
        self.id = "turn_" + uuid.uuid4().hex
        self.profile, self.home, self.sid, self.text, self.choice = profile, home, sid, text, choice
        self.gateway_cursor = None
        self.replay_epoch = uuid.uuid4().hex
        self._frames = OrderedDict()  # absolute sequence -> (monotonic insertion time, wire bytes)
        self._wire_bytes = 0
        self._head = 0  # next sequence; independent of eviction
        self._approval_frames = {}
        self._question_frames = {}
        self._terminal = None
        self.cond = threading.Condition()
        self.done = False
        self.started = time.time()
        self.ended = 0.0
        self.journal = None
        self.prepared = False
        # The admission's runtime fields (model_override), fixed when the pick is prepared so a retried or
        # recovered submit repeats exactly what was first sent. None: derive from the pick (older receipts).
        self.runtime = None
        self.frozen_text = None
        self.media = []
        # Universal media: while the turn waits for its digests it can still be stopped (no admission yet).
        self.preparing = False
        self.stop_requested = False
        self.media_caps = None
        self.ledger0 = None
        self.media_key = ""  # digest of a follow-up's attachments, for idempotent retries
        self.restored = False
        self.canonical_sid = sid
        self.submission = None
        self.admission = None
        self.retired = False
        self.clarify = {}  # pending clarify prompt id -> execution generation
        # Guidance Hermes accepted but hasn't read yet: id -> (match key, accepted at). Hermes reads a steer at
        # its next pause (between tool calls) and writes it to the transcript as a user row of kind "steer".
        self.unread_steers = {}
        self.steer_checked = 0.0
        self.generation = None
        self.client = None
        self.steer_receipts = {}
        self.prompts: dict = {}  # prompt_id -> execution_generation of approvals still open
        self.served = {}
        # Projects scope for this one turn (None = off): {store, project, profile, output_dir, suffix, summary}.
        self.workspace = workspace
        self.captured = False
        self.steered = False
        # The grant that sent the turn (its phone-turn marker names that phone), the streams attached per grant,
        # and what bridge_push already announced for it (once per outcome, once per prompt).
        self.device_id = None
        self.watchers = {}
        self.notified = False
        self.alerted = set()
        # Phone-turn markers (bridge_phone_context): the files that tell Hermes this turn came from the phone.
        self.phone_key = None
        self.phone_sids = []
        self.phone_marks = set()
        # The fast voice lane (bridge_lane), `on` only: run.started's `lane` for an agent-driven spoken turn, the lean
        # reply that owns the turn until it answers or hands off, and whether a late handoff already sent run.started.
        self.lane_label = None
        self.lane_run = None
        self.lane_started = False
        self.lane_recorded = None  # a fast reply: whether the lane's ExchangeSink recorded the exchange in the chat

    def attach(self, device):
        with self.cond:
            self.watchers[device] = self.watchers.get(device, 0) + 1

    def detach(self, device):
        with self.cond:
            self.watchers[device] = max(0, self.watchers.get(device, 0) - 1)

    def _trim(self, now):
        while self._frames:
            when, _ = next(iter(self._frames.values()))
            if self._wire_bytes <= REPLAY_BYTES and now - when < REPLAY_SECONDS:
                break
            _, (_, wire) = self._frames.popitem(last=False)
            self._wire_bytes -= len(wire)

    def push(self, name, *, _voice_live=True, **fields):
        with self.cond:
            ev = {**fields, "event": name, "seq": self._head, "turn_id": self.id,
                  "session_id": self.sid, "timestamp": time.time()}
            wire = _sse(ev)
            now = time.monotonic()
            self._frames[self._head] = (now, wire)
            self._head += 1
            self._wire_bytes += len(wire)
            self._trim(now)
            prompt = fields.get("request_id")
            if name == "approval.request" and prompt:
                self._approval_frames[prompt] = ev
            elif name == "approval.resolved":
                self._approval_frames.pop(prompt, None)
            elif name == "clarify.request" and prompt:
                self._question_frames[prompt] = ev
            elif name == "clarify.resolved":
                self._question_frames.pop(prompt, None)
            elif name in ("run.failed", "run.completed", "run.cancelled"):
                # The transcript holds the answer. Keep just its outcome after replay expires.
                self._terminal = {"event": name, "error": str(fields.get("error", ""))[:2000]}
                self._approval_frames.clear()
                self._question_frames.clear()
            if _voice_live and VOICE_HOOK:
                try:
                    VOICE_HOOK(self, name, fields)  # preserve the same order as the SSE sequence
                except Exception:
                    pass
            self.cond.notify_all()
        if name in PUSH_EVENTS and EVENT_HOOK:
            try:
                _HOOKS.submit(_run_hook, self, name, dict(fields))
            except RuntimeError:
                pass  # interpreter shutting down: no more alerts, and the turn still ends
        if ACTIVITY_HOOK and name in ACTIVITY_EVENTS:
            try:
                _HOOKS.submit(_run_activity_hook, self, name, dict(fields))
            except RuntimeError:
                pass

    def replay(self, offset, timeout=15, *, reset=False):
        """Return immutable frames, next offset, completion and whether this is a checkpoint."""
        with self.cond:
            self._trim(time.monotonic())
            if not reset and offset == self._head and not self.done:
                self.cond.wait_for(lambda: self._head != offset or self.done, timeout)
                self._trim(time.monotonic())
            first = next(iter(self._frames), self._head)
            if reset or offset < first or offset > self._head:
                checkpoint = {"event": "stream.checkpoint", "seq": self._head - 1, "turn_id": self.id,
                              "session_id": self.sid, "approvals": list(self._approval_frames.values()),
                              "questions": list(self._question_frames.values()), "terminal": self._terminal}
                return [_sse(checkpoint)], self._head, self.done, True
            frames = []
            size = 0
            while offset < self._head and len(frames) < REPLAY_BATCH_FRAMES and size < REPLAY_BATCH_BYTES:
                wire = self._frames[offset][1]
                frames.append(wire)
                size += len(wire)
                offset += 1
            return frames, offset, self.done and offset == self._head, False

    @property
    def events(self):
        """Decoded retained history for diagnostic callers. SSE readers use replay()."""
        with self.cond:
            self._trim(time.monotonic())
            return [json.loads(wire.split(b"\ndata: ", 1)[1]) for _, wire in self._frames.values()]

    def finish(self):
        with self.cond:
            self.done, self.ended = True, time.time()
            self.cond.notify_all()

    def summary(self):
        waiting = "question" if self.clarify else "approval" if self._approval_frames else None
        return {"turn_id": self.id, "profile": self.profile, "session_id": self.sid, "done": self.done,
                "age": int(time.time() - self.started), "events": self._head,
                "started_at": self.started, "ended_at": self.ended or None, "waiting": None if self.done else waiting,
                "attachments": [{"mime": m["mime"], "status": "staged" if self.admission is None else "submitted"}
                                for m in self.media if not m.get("sheet_of")]}


def _tool_name(pl):
    t = pl.get("tool")
    if isinstance(t, dict):
        return t.get("name") or t.get("tool_name") or "tool"
    return pl.get("name") or pl.get("tool_name") or (t if isinstance(t, str) else None) or "tool"


_STATUS_OUTCOME = {"complete": "completed", "completed": "completed",
                   "interrupted": "cancelled", "cancelled": "cancelled", "stopped": "cancelled"}


async def _capture(turn, pl, kind):
    """Save a project turn's output files, only from this turn's own successful terminal admission."""
    ws = turn.workspace
    if not ws or turn.captured:
        return
    turn.captured = True  # one attempt; whatever happens the output directory is gone afterwards
    admission = pl.get("admission_id")
    text = pl.get("content") or pl.get("text") or ""
    matched = bool(turn.admission) and admission == turn.admission and not turn.steered and isinstance(text, str)
    try:
        if kind == "completed" and matched:
            await asyncio.to_thread(ws["store"].capture, ws["project"], turn.profile, turn.canonical_sid,
                                    ws["output_dir"], text)
    except Exception as e:  # never echo paths or content; only the store's own fixed limit message
        full = getattr(e, "code", None) == 507 and type(e).__name__ == "WorkspaceError"
        turn.push("status", text=str(e) if full else "Couldn't save this turn's project files.")
    finally:
        try:
            await asyncio.to_thread(ws["store"].discard_output, ws["output_dir"])
        except Exception:
            pass


def _outcome(pl):
    status = str(pl.get("status") or "").lower()
    outcome = str(pl.get("outcome") or "").lower()
    # Both fields describe the same terminal event. An unknown or conflicting value
    # cannot confirm that a reply completed.
    kinds = {_STATUS_OUTCOME.get(value, "failed") for value in (status, outcome) if value}
    return kinds.pop() if len(kinds) == 1 else "failed"


# Set by the bridge: (profile, session id) -> Hermes's per-model cost ledger for that chat. A turn's cost is
# the ledger after it minus the ledger before it, so it uses Hermes's own prices and billing rules.
LEDGER = None
COST_SUMMARY = None
COST_DELTA = None


def _ledger_for(profile, sid):
    try:
        return LEDGER(profile, sid) if LEDGER else None
    except Exception:
        return None


def _ledger(turn):
    return _ledger_for(turn.profile, getattr(turn, "canonical_sid", None) or turn.sid)


def _record_runtime(turn, usage):
    """A policy's provider can differ from the provider that answered after a fallback."""
    if not isinstance(usage, dict):
        return
    model = usage.get("fallback_model") or usage.get("model")
    if model:
        if turn.served.get("model") != model:
            turn.served.pop("provider", None)
        turn.served["model"] = model
    if model and (provider := usage.get("billing_provider") or usage.get("provider")):
        turn.served["provider"] = provider
    if usage.get("fallback_model"):
        turn.served["fallback"] = True
    if usage.get("reasoning") is not None:
        turn.served["reasoning_tokens"] = usage["reasoning"]


async def _cost_after(turn):
    """The cost ledger once the reply is in. A SQLite read, so it runs off the turn loop every chat shares."""
    if turn.ledger0 is None or not (COST_DELTA and COST_SUMMARY):
        return None
    return await asyncio.to_thread(_ledger, turn)


def _settle(turn, pl, after=None):
    """End the turn from a completion payload. An unknown outcome never confirms completion.
    `after` is the cost ledger read by `_cost_after`; this runs on the turn loop and never touches the disk."""
    kind = _outcome(pl)
    outcome = str(pl.get("outcome") or "").lower()
    if kind == "cancelled":
        turn.push("run.cancelled", output=pl.get("content") or pl.get("text") or "")
    elif kind == "failed":
        msg = pl.get("error") or pl.get("content") or pl.get("text") or "The turn did not finish."
        if outcome == "unknown":
            msg = "Hermes lost track of this reply. Check the chat on your Mac before sending it again."
        turn.push("run.failed", error=msg)
    else:
        _record_runtime(turn, pl.get("usage"))
        if getattr(turn, "latency", None) is not None:
            turn.latency.usage(pl.get("usage"), False)
        # Native admission receipts report the actual route at the top level.
        if pl.get("model"):
            _record_runtime(turn, {"model": pl["model"], "provider": pl.get("provider")})
            if getattr(turn, "latency", None) is not None:
                turn.latency.usage({"model": pl["model"], "provider": pl.get("provider")}, False)
        if turn.ledger0 is not None and after is not None and COST_DELTA and COST_SUMMARY:
            turn.served["cost"] = COST_SUMMARY(COST_DELTA(turn.ledger0, after))
        turn.push("run.completed", output=pl.get("content") or pl.get("text") or "",
                  runtime=dict(turn.served), requested_model=turn.choice.get("model"), outcome=outcome or "completed")
    return kind


async def _recover_gap(c, turn, snapshot=None):
    """The event stream lost frames. True when the turn turned out to be finished (and was settled)."""
    snap = snapshot if snapshot is not None else await _resume(c, turn.canonical_sid)
    row = next((r for r in snap.get("pending") or [] if r.get("admission_id") == turn.admission), None)
    if row is not None and row.get("status") != "unknown":
        if row.get("status") == "queued" and not getattr(turn, "paused_noted", False) and any(
                r.get("status") == "unknown" for r in snap.get("pending") or []):
            # The gateway restarted mid-reply and holds the queue until that loss is acknowledged.
            turn.paused_noted = True
            turn.push("queue.paused", text="Hermes restarted during an earlier reply. Your message is saved and "
                      "waiting. Open the chat and tap Continue to send it.")
        return False  # still queued or running: its completion is still owed to this socket
    try:
        receipt = await _rpc(c, "prompt.receipt", session_id=turn.canonical_sid, admission_id=turn.admission, include_result=True)
    except TurnError:
        receipt = {}
    result = receipt.get("result")
    if not isinstance(result, dict):
        result = {}
    if receipt.get("status") in ("started", "queued"):
        return False
    # "terminal" includes cancellation and worker loss. The admission's outcome
    # determines which event the phone should paint after a gap.
    outcome = receipt.get("outcome") if receipt.get("status") == "terminal" else "unknown"
    merged = {**result, "text": result.get("text") or result.get("final_response") or "",
              "status": result.get("status") or "", "outcome": outcome or "unknown",
              "admission_id": receipt.get("admission_id") or result.get("admission_id")}
    await _capture(turn, merged, _outcome(merged))
    _settle(turn, merged, await _cost_after(turn))
    return True


def _turn_text(turn):
    if turn.frozen_text is not None:
        return turn.frozen_text
    text = turn.text
    suffix = (turn.workspace or {}).get("suffix")
    if suffix:
        text = (text + "\n\n" if text else "") + suffix
    return text + _media_notes(turn.media, caps=turn.media_caps)


_AUDIO_EXT = {".m4a", ".mp3", ".wav", ".aac", ".caf", ".ogg", ".oga", ".opus", ".flac", ".amr", ".aiff", ".aif", ".webm"}
_TRANSCRIBE = r"""
import json, os, sys
try:  # the profile's .env, the way the gateway loads it at startup (STT keys live there)
    from hermes_cli.config import load_env
    for k, v in (load_env() or {}).items():
        os.environ.setdefault(k, v)
except Exception:
    pass
from tools.transcription_tools import transcribe_audio
try:
    r = transcribe_audio(sys.argv[1], source="gateway")
except Exception as e:
    r = {"success": False, "error": type(e).__name__}
print(json.dumps({"ok": bool(r.get("success")), "text": r.get("transcript") or "", "error": r.get("error") or ""}))
"""


def _ffprobe():
    """ffprobe from PATH, else the copy Hermes ships under ~/.hermes/tools."""
    import shutil
    found = shutil.which("ffprobe")
    if found:
        return found
    tools = Path.home() / ".hermes" / "tools"
    hits = sorted(tools.glob("ffmpeg-*/ffprobe")) if tools.is_dir() else []
    return str(hits[-1]) if hits else None


def _probe(path, timeout=20):
    """Duration, resolution, codec and audio presence for a video, or None when ffprobe isn't there."""
    import subprocess
    tool = _ffprobe()
    if tool is None:
        return None
    try:
        done = subprocess.run([tool, "-v", "quiet", "-print_format", "json", "-show_streams", "-show_format", str(path)],
                              capture_output=True, text=True, timeout=timeout)
        info = json.loads(done.stdout or "{}")
    except Exception:
        return None
    video = next((st for st in info.get("streams", []) if st.get("codec_type") == "video"), None)
    if video is None:
        return None
    audio = [st for st in info.get("streams", []) if st.get("codec_type") == "audio"]
    tracks = [_track(st) for st in info.get("streams", [])]
    fps = ""
    rate = video.get("avg_frame_rate") or ""
    if "/" in rate:
        n, _, d = rate.partition("/")
        try:
            fps = "%.1f" % (float(n) / float(d)) if float(d) else ""
        except ValueError:
            fps = ""
    try:
        duration = float(info.get("format", {}).get("duration") or 0)
    except ValueError:
        duration = 0
    return {"width": video.get("width"), "height": video.get("height"), "codec": video.get("codec_name"),
            "fps": fps, "duration": duration, "audio_tracks": len(audio),
            "audio_codecs": sorted({st.get("codec_name") for st in audio if st.get("codec_name")}),
            "tracks": tracks, "extra": _extra_tracks(tracks)}


def _track(stream):
    """One stream as the note names it: kind, codec, size, handler name and whether it is a stereo (spatial) view."""
    tags = {str(k).lower(): v for k, v in (stream.get("tags") or {}).items()}
    side = [str(s.get("side_data_type") or "") for s in stream.get("side_data_list") or []]
    stereo = any("stereo" in s.lower() for s in side) or "multiview" in str(stream.get("profile") or "").lower() or (
        len(stream.get("view_ids_available") or []) > 1 if isinstance(stream.get("view_ids_available"), list) else False)
    return {"type": stream.get("codec_type") or "data", "codec": stream.get("codec_name") or stream.get("codec_tag_string") or "",
            "width": stream.get("width"), "height": stream.get("height"),
            "handler": str(tags.get("handler_name") or tags.get("title") or "").strip(), "stereo": bool(stereo)}


def _extra_tracks(tracks):
    """Words for what an iPhone puts beside the picture and sound: a second video track or stereo views (spatial
    video), timed metadata and disparity tracks (Cinematic mode's focus and depth). Empty for an ordinary video."""
    words = []
    videos = [t for t in tracks if t["type"] == "video" and t["codec"] not in ("mjpeg", "png")]
    if any(t["stereo"] for t in videos):
        words.append("stereo views (an iPhone spatial video: MV-HEVC with left and right eye)")
    for n, t in enumerate(videos[1:], 2):
        size = " %sx%s" % (t["width"], t["height"]) if t.get("width") and t.get("height") else ""
        name = (" named %s" % json.dumps(t["handler"])) if t["handler"] else ""
        words.append("video track %d (%s%s%s)" % (n, t["codec"] or "video", size, name))
    data = [t for t in tracks if t["type"] in ("data", "subtitle")]
    if data:
        names = sorted({t["handler"] or t["codec"] or "data" for t in data})
        words.append("%d timed metadata track%s (%s; on an iPhone Cinematic video these carry focus and depth)"
                     % (len(data), "" if len(data) == 1 else "s", ", ".join(names)))
    return words


def _image_facts(item):
    """Frames of a burst (HEICS) and the depth or portrait matte inside a Portrait HEIC, read with pillow-heif.
    Empty when there is nothing extra or the reader isn't there."""
    path = Path(item.get("path") or "")
    if path.suffix.lower() not in (".heic", ".heif", ".heics", ".hif"):
        return {}
    try:
        import pillow_heif
        heif = pillow_heif.open_heif(str(path), convert_hdr_to_8bit=True)
        primary = heif[heif.primary_index] if hasattr(heif, "primary_index") else heif[0]
        facts = {"frames": len(heif)}
        info = getattr(primary, "info", {}) or {}
        depth = info.get("depth_images") or []
        aux = info.get("aux") or {}
        facts["depth"] = len(depth) > 0 or any("depth" in str(k).lower() or "disparity" in str(k).lower() for k in aux)
        facts["matte"] = any("portraiteffectsmatte" in str(k).lower().replace(":", "").replace("_", "")
                             or "matte" in str(k).lower() for k in aux)
        if path.suffix.lower() == ".heics" or facts["frames"] == 1:
            facts["frames"] = max(facts["frames"], _sequence_frames(path))
        return facts
    except Exception:
        # The sequence track is readable even without the optional image decoder.
        return {"frames": _sequence_frames(path)} if path.suffix.lower() == ".heics" else {}


def _sequence_frames(path, timeout=20):
    """Frames in an image sequence (a burst's HEICS keeps them as a track, which pillow-heif reads as one image)."""
    import subprocess
    tool = _ffprobe()
    if tool is None:
        return 1
    try:
        done = subprocess.run([tool, "-v", "quiet", "-print_format", "json", "-show_streams", str(path)],
                              capture_output=True, text=True, timeout=timeout)
        streams = json.loads(done.stdout or "{}").get("streams", [])
        return max([int(s.get("nb_frames") or 1) for s in streams] or [1])
    except Exception:
        return 1


def _archive_listing(path, limit=50):
    """Up to `limit` entries of a zip or tar, never extracted. None for anything else."""
    import tarfile, zipfile
    name = str(path).lower()
    try:
        if name.endswith(".zip"):
            with zipfile.ZipFile(path) as z:
                infos = z.infolist()
                return [i.filename for i in infos[:limit]], len(infos), sum(i.file_size for i in infos)
        if name.endswith((".tar", ".tar.gz", ".tgz", ".tar.bz2")):
            with tarfile.open(path) as t:
                members = [m for m in t.getmembers() if m.isfile()]
                return [m.name for m in members[:limit]], len(members), sum(m.size for m in members)
    except Exception:
        return [], 0, 0
    return None


_FILE_KINDS = {
    ".stl": "a 3D mesh (STL)", ".obj": "a 3D mesh (OBJ)", ".ply": "a 3D point cloud (PLY)",
    ".3mf": "a 3D print file (3MF)", ".gcode": "3D printer instructions (G-code)",
    ".step": "a CAD model (STEP)", ".stp": "a CAD model (STEP)", ".scad": "an OpenSCAD script",
    ".f3d": "a Fusion 360 design", ".blend": "a Blender scene",
    ".glb": "a 3D scene (glTF)", ".gltf": "a 3D scene (glTF)", ".usdz": "a 3D scene (USDZ)",
    ".dng": "a RAW photo (DNG, ProRAW on iPhone)", ".heics": "a burst photo (HEIC sequence)"}


def _is_audio(item):
    return str(item.get("mime") or "").startswith("audio/") or Path(item.get("path") or "").suffix.lower() in _AUDIO_EXT


def transcribe_media(media, home, timeout=180):
    """Start (or reuse) the digest of every video and audio file (bridge_digest: transcript, key frames, screen text,
    contact sheets, built in the background on this computer); the turn waits for them in _prepare_media. Videos are
    probed here too, quickly, for the note.

    Without ffmpeg there is no digest, and audio falls back to what the gateway does for Telegram voice notes:
    Hermes's own speech-to-text in that bot's profile, in a child process so one profile's settings never leak into
    the bridge. Either way the result rides on the staged item, so it survives a restart."""
    import subprocess
    for item in media:
        if item.get("copy_of") or item.get("sheet_of"):
            continue
        if str(item.get("mime") or "").startswith("video/") and "probe" not in item:
            item["probe"] = _probe(item["path"]) or {}
        if "digest" not in item and digests_enabled():
            try:
                folder = bridge_digest.ensure(item["path"], sha=item.get("sha256"), name=item.get("name"),
                                              mime=item.get("mime"))
                if folder is not None:
                    item["digest"] = str(folder)
                    item["digest_view"] = str(bridge_digest.export(folder, home))
            except Exception as exc:
                print("media digest not started: %s" % type(exc).__name__, file=sys.stderr, flush=True)
        if not _is_audio(item) or "transcript" in item or "digest" in item:
            continue
        try:
            import hermes_cli
            env = {**os.environ, "HERMES_HOME": str(home)}
            done = subprocess.run([sys.executable, "-c", _TRANSCRIBE, item["path"]], capture_output=True, text=True,
                                  timeout=timeout, env=env, cwd=str(Path(hermes_cli.__file__).resolve().parents[1]))
            out = json.loads((done.stdout.strip().splitlines() or ["{}"])[-1])
        except Exception as e:
            out = {"ok": False, "error": type(e).__name__}
        item["transcript"] = out.get("text", "").strip() if out.get("ok") else ""
        if not item["transcript"]:
            item["transcript_error"] = str(out.get("error") or "no speech found")[:200]
    return media


def digests_enabled():
    """Digests need ffmpeg; HM_MEDIA_DIGEST=0 turns them off."""
    return os.environ.get("HM_MEDIA_DIGEST", "1") != "0" and bool(bridge_digest.tool("ffmpeg") and bridge_digest.tool("ffprobe"))


def _media_route(home, choice, sid):
    """(model, provider) the turn will run, as far as the bridge can tell: the phone's pick, else the chat's own
    setting, else (None, None) for the profile's default (the capability probe reads its config)."""
    choice = choice or {}
    if choice.get("model") and not choice.get("reset_model"):
        return choice["model"], choice.get("provider")
    if not choice.get("reset_model"):
        setting = _session_setting(home, sid)
        if setting:
            return setting.get("model"), setting.get("provider")
    return None, None


def media_capabilities(home, choice, sid):
    model, provider = _media_route(home, choice, sid)
    try:
        return bridge_media_plan.capabilities(home, model, provider)
    except Exception:
        return {"images": "text", "video_input": False, "video_tool": False, "family": "other", "source": "none"}


def attach_sheets(home, media, caps):
    """Native first: stage what bridge_media_plan.plan_attachments chose for this model (originals it takes, a PDF's
    pages, contact sheets, renders), within Hermes's per-message attachment count. Returns the new staged items,
    marked sheet_of (the file they belong to), role (primary or backup) and label."""
    room = min(caps.get("max_images", bridge_media.native_image_limit()), bridge_media.native_image_limit()) - sum(
        1 for m in media if _sent_natively(m) and not m.get("sheet_of"))
    out = []
    for entry in bridge_media_plan.plan_attachments(media, caps, slots=room):
        try:
            if entry["what"] == "original":
                staged = bridge_media_plan.stage_original(entry["source"], bridge_media._image_dir(home))
            else:
                staged = bridge_media_plan.stage_sheet({"path": entry["source"], "scale": entry.get("scale", 1.0)},
                                                       bridge_media._image_dir(home))
        except Exception:
            continue
        out.append({"path": str(staged), "mime": entry["mime"], "name": entry["label"], "size": staged.stat().st_size,
                    "native": True, "send_native": True, "sheet_of": entry["for"], "label": entry["label"],
                    "role": entry["role"], "what": entry["what"], "start": entry.get("start"), "end": entry.get("end")})
    return out


def _sent_natively(m):
    """Whether a staged item goes to the model as a native attachment: a photo's JPEG (as before), or anything the
    bridge staged for this model's native input (send_native)."""
    if m.get("native") is False:
        return False
    return m.get("send_native") is True or m["mime"] == bridge_media.JPEG


async def _prepare_media(turn):
    """Before the first submit: wait (bounded) for this turn's digests while the phone shows their progress, then
    fix the text and contact sheets for the model that will run it. 'cancelled' when Stop came first."""
    items = [m for m in turn.media if m.get("digest")]
    if not items or turn.frozen_text is not None or turn.admission is not None or turn.restored:
        return None
    turn.preparing = True
    try:
        turn.media_caps = await asyncio.to_thread(media_capabilities, turn.home, turn.choice, turn.sid)
        last = {"steps": None, "percent": -100}

        def progress(label):
            # A new step, or 10 more percent: a phone that predates `progress` logs each label as a line.
            import re
            steps, found = re.sub(r"\s*\d+%", "", label), re.search(r"(\d+)%", label)
            percent = int(found.group(1)) if found else 0
            if steps != last["steps"] or percent - last["percent"] >= 10:
                last.update(steps=steps, percent=percent)
                turn.push("status", text=label, progress=True)

        # The bridge is a pipe: the original file goes to the agent and the turn starts now. A model that takes the
        # file's kind natively never waits for the digest (it keeps building in the background and the agent can
        # open it). Only a model that can't read the file at all waits, briefly, for something it can read.
        def native(item):
            kind = bridge_digest.status(item["digest"]).get("kind")
            want = {"image": "image", "video": "video", "audio": "audio"}.get(kind)
            if kind == "document":
                want = "pdf" if str(item.get("path", "")).lower().endswith(".pdf") else None
            return bool(want and bridge_media_plan.deliver(turn.media_caps, want))

        if all(native(i) for i in items):
            wait = 0
        else:
            wait = min(bridge_media_plan.WAIT_SECONDS, bridge_media_plan.BACKUP_WAIT_SECONDS)
        await asyncio.to_thread(bridge_media_plan.wait_all, items, wait, progress, lambda: turn.stop_requested)
        if turn.stop_requested:
            turn.push("run.cancelled")
            return "cancelled"
        if not bridge_media_plan.deliver(turn.media_caps, "image"):
            # A model that sees no pictures gets a line per scene, from the profile's vision model, kept in the digest.
            for item in items:
                if bridge_digest.status(item["digest"]).get("kind") == "video":
                    await asyncio.to_thread(bridge_media_plan.ensure_captions, turn.home, item["digest"])
        turn.media += await asyncio.to_thread(attach_sheets, turn.home, turn.media, turn.media_caps)
        text = _turn_text(turn)
        turn.frozen_text = text
        if turn.journal:
            await asyncio.to_thread(turn.journal.reprompt, turn, text)
        return None
    finally:
        turn.preparing = False


async def _prepare_follow_up(turn, staged, choice, wait):
    """A queued or steered message's media: a short wait (the phone is waiting on the request), then notes for the
    model. What isn't ready yet is named in the note with the command that waits for it."""
    items = [m for m in staged if m.get("digest")]
    if not items:
        return staged, None
    caps = await asyncio.to_thread(media_capabilities, turn.home, choice or turn.choice, turn.sid)
    await asyncio.to_thread(bridge_media_plan.wait_all, items, wait)
    return staged, caps


def _video_files(media):
    """Mark staged MP4s as plain video files (no analysis consent), so the note hands them over by path."""
    for item in media:
        if item.get("mime") == bridge_media.MP4:
            item["file"] = True
    return media


def _one_note(item, media, images_by_path, plan_caps, photo_details):
    """The note for one staged file ("" for one that needs none, like a photo attached natively)."""
    text = ""
    if item.get("sheet_of"):
        return text  # a contact sheet or preview the bridge attached: described with its file
    kind = bridge_digest.status(item["digest"]).get("kind") if item.get("digest") else None
    if kind == "image":
        photo_details.append(item)  # described as a photo below, its details after
    # What the bridge attached for this file (originals, pages, sheets, renders). A steer carries text only.
    attached = [m for m in media if m.get("sheet_of") == item["path"]] if not images_by_path else []
    if item.get("digest") and kind in bridge_digest.FILE_KINDS and kind != "image":
        try:
            text += "\n\n" + bridge_media_plan.file_note(item, plan_caps, attached=attached)
            raw = _inline_text(item)
            if raw is not None:
                text += "\n[Content of %s, as sent]:\n%s" % (item.get("name") or Path(item["path"]).name, raw)
            return text
        except Exception as exc:
            print("file note fell back: %s" % type(exc).__name__, file=sys.stderr, flush=True)
    if item.get("digest") and kind not in bridge_digest.FILE_KINDS and not (
            item["mime"] == bridge_media.MP4 and not item.get("file")):
        try:
            if bridge_digest.classify(item["path"], item.get("mime")) == "audio" or kind == "audio":
                text += "\n\n" + bridge_media_plan.audio_note(item, plan_caps, attached=attached)
            else:
                text += "\n\n" + bridge_media_plan.video_note(item, plan_caps, attached=attached)
            return text
        except Exception as exc:
            print("media note fell back: %s" % type(exc).__name__, file=sys.stderr, flush=True)
    if item["mime"] == bridge_media.MP4 and not item.get("file"):
        text += ("\n\nThe user attached a video clip and consented to auxiliary video processing. "
                 "Use video_analyze with video_url set to the following local file path to answer their question. "
                 "If analysis fails, explain the limitation. Local file path: " + json.dumps(item["path"]))
        return text
    name = item.get("name") or Path(item["path"]).name
    for what, meaning in ((" depth map.png", "depth map (lighter is nearer)"),
                          (" portrait matte.png", "portrait effects matte (white is the subject)")):
        if name.lower().endswith(what):
            text += ("\n\nThe image named %s is the %s of the user's Portrait photo %s, sent beside it."
                     % (json.dumps(name), meaning, json.dumps(name[:-len(what)])))
    if _is_audio(item) and item.get("transcript"):
        # Hermes's own voice-note format (gateway.run_inbound_transcription.transcript_note).
        text += "\n\n\"%s\"\n[User sent audio: %s]" % (item["transcript"], item["path"])
        return text
    if _is_audio(item):
        text += ("\n\nThe user sent an audio file named %s (%s) that could not be transcribed (%s). It is saved at "
                 "the following local path. Use an appropriate available tool to read or process it; do not "
                 "execute it. Local file path: %s" % (json.dumps(name), item.get("mime") or "audio",
                                                      item.get("transcript_error") or "no transcript",
                                                      json.dumps(item["path"])))
        return text
    if item.get("copy_of"):
        return text  # the JPEG copy of a HEIC/PNG photo: described with its original
    if item.get("jpeg_copy"):
        facts = _image_facts(item)
        extra = ""
        if facts.get("frames", 1) > 1 or Path(item["path"]).suffix.lower() == ".heics":
            n = max(1, facts.get("frames", 1))
            extra += (" It is a burst: %d frame%s in one HEIC sequence; the JPEG copy is its first frame. Pull the other "
                      "frames with pillow-heif or `ffmpeg -i` if you need them." % (n, "" if n == 1 else "s"))
        if facts.get("depth") or facts.get("matte"):
            kinds = [k for k, on in (("a depth map", facts.get("depth")), ("a portrait effects matte", facts.get("matte"))) if on]
            extra += (" It is a Portrait photo carrying %s; the phone sent them beside it as PNGs when it could."
                      % " and ".join(kinds))
        copy = next((m for m in media if m.get("copy_of") == item["path"]), {})
        seen = copy.get("native", True) and not images_by_path
        kind = "A JPEG copy scaled down to %d megapixels" % (bridge_media.MAX_PIXELS // 1_000_000) if (
            item["mime"] == bridge_media.JPEG) else "A full-resolution JPEG copy"
        text += ("\n\nThe user attached a photo named %s (%s, the original file, untouched). It is saved at %s. %s" % (
            json.dumps(name), item["mime"], json.dumps(item["path"]),
            "%s is attached so you can see it." % kind if seen else
            "%s to look at is at %s; use vision_analyze on it." % (kind, json.dumps(item["jpeg_copy"]))) + extra)
        return text
    if item["mime"] == bridge_media.JPEG:
        if images_by_path or not item.get("native", True):
            text += ("\n\nThe user attached an image named %s. It is saved at the following local path. "
                     "Use vision_analyze on it to see it. Local file path: %s" % (json.dumps(name), json.dumps(item["path"])))
        return text
    if str(item.get("mime") or "").startswith("video/"):
        facts = item.get("probe") or {}
        described = ""
        if facts.get("width") and facts.get("height"):
            described = ", %dx%d" % (facts["width"], facts["height"])
        if facts.get("duration"):
            described += ", %.1f seconds" % facts["duration"]
        if facts.get("codec"):
            described += ", %s" % facts["codec"]
        if facts.get("fps"):
            described += " at %s fps" % facts["fps"]
        if facts.get("audio_tracks"):
            described += ", audio: %s" % ", ".join(facts.get("audio_codecs") or ["yes"])
        if facts.get("extra"):
            described += "; it also has " + "; ".join(facts["extra"])
        heard = ""
        if item.get("transcript"):
            heard = ' Its audio track says: "%s".' % item["transcript"][:4000]
        text += ("\n\nThe user attached a video named %s (%s%s, %s bytes, the original file).%s It is saved at "
                 "the following local path. Watch it with video_analyze (video_url set to this path) if you have "
                 "it, otherwise pull frames with ffmpeg and look at those. Do not execute it. Local file path: %s"
                 % (json.dumps(name), item["mime"], described, item.get("size", "?"), heard, json.dumps(item["path"])))
        return text
    listing = _archive_listing(item["path"])
    if listing is not None:
        names, count, total = listing
        shown = ", ".join(json.dumps(n) for n in names)
        more = " (and %d more)" % (count - len(names)) if count > len(names) else ""
        text += ("\n\nThe user attached an archive named %s (%d files, %d bytes uncompressed): %s%s. It is saved "
                 "at %s. List or extract it yourself if you need the contents; do not execute anything from it."
                 % (json.dumps(name), count, total, shown, more, json.dumps(item["path"])))
        return text
    kind = _FILE_KINDS.get(Path(item["path"]).suffix.lower())
    if kind:
        text += ("\n\nThe user attached %s named %s (%s bytes). It is saved at the following local path. "
                 "Do not execute it. Local file path: %s" % (kind, json.dumps(name), item.get("size", "?"),
                                                             json.dumps(item["path"])))
        return text
    text += "\n\n" + _document_note(item, name)
    return text


def _media_notes(media, images_by_path=False, caps=None):
    """Text that hands staged files to the model by local path. Native image attachments need no note,
    except on a steer: Hermes's session.steer takes text only, so images are described by path too. Video and audio
    with a digest are handed over by bridge_media_plan for the model in `caps` (text-only when unknown)."""
    text = ""
    plan_caps = caps or {"images": "text", "video_input": False, "video_tool": False, "family": "other"}
    photo_details = []
    hinted = False
    for item in media:
        note = _one_note(item, media, images_by_path, plan_caps, photo_details)
        hint = _fileworks_hint(item, note)
        hinted = hinted or bool(hint)
        text += note + ("\n" + hint if hint else "")

    details = [_photo_detail(item) for item in photo_details]
    details = [d for d in details if d]
    if details:
        text += "\n\nAbout the photos (read on this computer):\n" + "\n".join(details)
    if hinted:
        text += ("\n\nEverything those lines name is already installed on this computer; use it rather than installing "
                 "packages.")
    return text


def _fileworks_hint(item, note):
    """Fileworks' recipes for this file (Bridge/fileworks/hint.py: only tools installed here, phrased as a
    fallback), under its note. Never instead of native handling: a photo the model already sees, the bridge's own
    contact sheets and JPEG copies get none."""
    if item.get("sheet_of") or item.get("copy_of"):
        return ""
    if item.get("mime") == bridge_media.JPEG and item.get("native", True) and not note:
        return ""
    try:
        return _hint_module().note(item["path"])
    except Exception:
        return ""


@functools.lru_cache(maxsize=1)
def _hint_module():
    """hint.py decides "installed" with shutil.which. A bridge started without run-bridge.sh's PATH (an older
    service definition) still finds what a terminal on this machine finds."""
    extra = [str(Path.home() / ".local" / "bin"), "/opt/homebrew/bin", "/usr/local/bin"]
    current = os.environ.get("PATH", "").split(os.pathsep)
    os.environ["PATH"] = os.pathsep.join(current + [d for d in extra if d not in current and os.path.isdir(d)])
    import importlib.util
    spec = importlib.util.spec_from_file_location("fileworks_hint", Path(__file__).resolve().parent / "fileworks" / "hint.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _photo_detail(item):
    """One line for a photo with a digest: camera, time, place (EXIF/GPS), and any text in it (OCR)."""
    try:
        facts = bridge_digest.file_facts(item["digest"])
        if not facts:
            return ""
        ocr = bridge_digest._read_json(Path(item["digest"]) / "ocr.json", {}) or {}
        lines = [l for i in ocr.get("images") or [] for l in i.get("lines") or []]
        name = item.get("name") or Path(item["path"]).name
        text = "- %s: %s" % (name, (facts.get("summary") or "").removeprefix("Image, "))
        if lines:
            shown = " | ".join(lines)
            text += " Text in it: " + (shown if len(shown) <= 1500 else shown[:1499] + "…")
        if facts.get("previews") and Path(item["path"]).suffix.lower().lstrip(".") in {"dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2"}:
            text += " Developed copy: %s" % (Path(item.get("digest_view") or item["digest"]) / facts["previews"][0]["path"])
        return text
    except Exception:
        return ""


# Hermes's own inbound-document conventions (gateway/run.py _build_document_context_note, Telegram's
# MAX_TEXT_INJECT_BYTES and gateway/platforms/base.py _TEXT_INJECT_EXTENSIONS), so a file from the phone reaches the
# model exactly the way one from Telegram or Discord does. Copied, not imported: gateway.run is the whole gateway.
_TEXT_INLINE_BYTES = 100 * 1024
_TEXT_EXTENSIONS = {
    ".txt", ".md", ".markdown", ".csv", ".tsv", ".log", ".json", ".jsonl", ".ndjson", ".xml", ".yaml", ".yml",
    ".toml", ".ini", ".cfg", ".conf", ".env", ".properties", ".html", ".htm", ".css", ".scss", ".sass", ".less",
    ".py", ".pyi", ".js", ".mjs", ".cjs", ".ts", ".tsx", ".jsx", ".sh", ".bash", ".zsh", ".fish", ".ps1", ".bat",
    ".c", ".h", ".cpp", ".cc", ".hpp", ".cs", ".java", ".kt", ".go", ".rs", ".rb", ".php", ".pl", ".lua", ".r",
    ".jl", ".swift", ".m", ".scala", ".clj", ".ex", ".exs", ".erl", ".sql", ".graphql", ".proto", ".tf", ".hcl",
    ".srt", ".vtt", ".tex", ".bib", ".rst", ".org", ".gcode", ".stl", ".obj", ".svg", ".ics", ".vcf", ".diff", ".patch"}
# What Hermes's read_file turns into text by itself (tools/read_extract.py: built in, or through anydoc).
_EXTRACTABLE = {".pdf", ".docx", ".doc", ".pptx", ".ppt", ".xlsx", ".xlsm", ".xls", ".odt", ".odp", ".ods",
                ".rtf", ".epub", ".ipynb"}


def _inline_text(item):
    path = Path(item["path"])
    if path.suffix.lower() not in _TEXT_EXTENSIONS and not str(item.get("mime") or "").startswith("text/"):
        return None
    try:
        if path.stat().st_size > _TEXT_INLINE_BYTES:
            return None
        return path.read_bytes().decode("utf-8")
    except (OSError, UnicodeDecodeError):
        return None


def _document_note(item, name):
    path, mime = item["path"], str(item.get("mime") or "application/octet-stream")
    suffix = Path(path).suffix.lower()
    display = name.replace("'", "\u2019")
    content = _inline_text(item)
    if content is not None:
        return ("[The user sent a text document: '%s'. Its content has been included below. The file is also saved at: "
                "%s]\n[Content of %s]:\n%s" % (display, path, display, content))
    if mime.startswith("text/") or suffix in _TEXT_EXTENSIONS:
        return ("[The user sent a text document: '%s'. It is saved at: %s. Its content is not inlined here. Read the "
                "cached file yourself before answering when the user's request involves its contents.]" % (display, path))
    if mime.startswith("video/"):
        return ("[The user sent a video: '%s' (%s). It is saved at: %s. Look at it with video_analyze, or pull frames "
                "with ffmpeg and look at those with vision_analyze; ffmpeg can also extract its audio for "
                "transcription.]" % (display, mime, path))
    if mime.startswith("image/"):
        return ("[The user sent an image file: '%s' (%s). It is saved at: %s, but no viewable copy could be made. "
                "Try converting it with sips or ffmpeg, then look at the result with vision_analyze.]" % (display, mime, path))
    hint = ("To read it, extract the document's text yourself, for example with the terminal tool or the "
            "ocr-and-documents skill, before answering, instead of asking the user to paste the contents.")
    if suffix in _EXTRACTABLE:
        hint = ("read_file extracts its text directly (PDF, Word, PowerPoint, Excel, OpenDocument, RTF and EPUB). If "
                "a PDF has no text layer it is a scan: render its pages with pdftoppm and look at them with "
                "vision_analyze. Read it before answering, instead of asking the user to paste the contents.")
    elif item.get("preview"):
        hint = ("It is an Apple iWork document (a ZIP bundle). Its PDF preview was extracted to %s; read that with "
                "read_file. For the raw contents, list the bundle with `unzip -l`." % item["preview"])
    elif suffix in bridge_media.IWORK:
        hint = ("It is an Apple iWork document (a ZIP bundle). List it with `unzip -l`; a QuickLook/Preview.pdf inside, "
                "extracted to a scratch folder, can be read with read_file.")
    elif suffix in (".zip", ".tar", ".gz", ".tgz", ".7z", ".rar"):
        hint = ("It is an archive: list its contents first (for example `unzip -l` or `tar -tf`), then extract into a "
                "scratch folder before reading. Never run anything from it.")
    return ("[The user sent a document: '%s' (%s). It is saved at: %s. %s Do not execute it.]"
            % (display, mime, path, hint))


def _follow_up_frames(attachments):
    """Decoded follow-up attachments. A follow-up never carries video-analysis consent, so an MP4 here is an ordinary
    video file handed over by path, like any other video."""
    if not attachments:
        return []
    try:
        return bridge_media.decode(attachments, clips=False)
    except bridge_media.MediaError as exc:
        raise TurnError(str(exc)) from None


def _frames_digest(frames):
    """One key for a follow-up's attachments, for idempotent retries. Each frame already carries its SHA-256: an
    uploaded file's frame holds a path, not bytes, so hashing the third field crashed every steer or queued
    follow-up that carried an upload (TypeError: object supporting the buffer API required)."""
    return hashlib.sha256(b"".join(bytes.fromhex(digest) + mime.encode() for _, digest, _, mime in frames)).hexdigest() if frames else ""


def _lat(turn, stage):
    lat = getattr(turn, "latency", None)  # only voice turns carry one
    if lat is not None:
        lat.mark(stage)


async def _drive_connection(turn: Turn):
    if turn.journal and turn.admission is None and time.time() - turn.started >= 3 * 3600:
        turn.push("run.failed", error="The original send expired. Check the saved chat before sending again.")
        return
    async with connect(turn.home) as c:
        _lat(turn, "gateway_connected")
        backlog = deque()
        if turn.gateway_cursor and turn.admission:
            epoch, seq = turn.gateway_cursor
            replay = await _rpc(c, "session.events.since", session_id=turn.canonical_sid,
                                replay_epoch=epoch, last_sequence=seq)
            if not replay.get("snapshot_required"):
                backlog.extend({"method": "event", "params": event} for event in replay.get("events", []))
            else:
                turn.gateway_cursor = None
        # On reconnect Hermes delivers frames between the replay read and this subscription.
        snapshot = await _resume(c, turn.sid)
        canonical = snapshot.get("session_id") or turn.sid
        if turn.gateway_cursor is None and snapshot.get("replay_epoch") and isinstance(snapshot.get("last_sequence"), int):
            turn.gateway_cursor = snapshot["replay_epoch"], snapshot["last_sequence"]
        if turn.ledger0 is None:
            turn.ledger0 = await asyncio.to_thread(_ledger_for, turn.profile, canonical) or {}
        if turn.prepared and turn.canonical_sid != canonical:
            raise TurnError("The original chat identity changed. Check its history before sending again.", 409)
        turn.canonical_sid = canonical
        if turn.workspace and (snapshot.get("stored_session_id") != turn.sid or turn.canonical_sid != turn.sid):
            # The chat the phone named is not the one the gateway resumed: send nothing, attach nothing.
            turn.push("run.failed", error="This chat's identity could not be confirmed. Nothing was sent.")
            return
        following_queue = turn.admission is not None
        applied = await _prepare_pick(c, turn) if turn.choice and not following_queue and not turn.prepared else {}
        if turn.stop_requested and not turn.admission:
            turn.push("run.cancelled", text="Stopped before sending.")
            return
        if turn.journal and not turn.prepared:
            await asyncio.to_thread(turn.journal.prepared, turn)
            turn.prepared = True
        params = {"session_id": turn.sid, "submission_id": turn.submission or uuid.uuid4().hex, "text": _turn_text(turn)}
        images = [m for m in turn.media if _sent_natively(m)]
        if images:
            params["attachments"] = [{"path": m["path"], "mime": m["mime"]} for m in images]
        params.update(turn.runtime if turn.runtime is not None else _admission_runtime(turn.choice))
        params.update(getattr(turn, "voice_params", {}))
        # Before the submit (or while a queued one waits): Hermes reads this at the turn's start to know it's
        # writing for a phone. Under every id the turn may run as.
        await asyncio.to_thread(phone_context.mark, turn, turn.sid, canonical, snapshot.get("stored_session_id"))
        if following_queue:
            if backlog:
                # Rebuild the missed steps before settling an already-terminal receipt.
                backlog.append(None)
            elif await _recover_gap(c, turn, snapshot):
                return
            for prompt in snapshot.get("prompts") or []:
                if (prompt.get("kind") == "clarify" and prompt.get("prompt_id") and turn.generation is not None
                        and prompt.get("execution_generation") == turn.generation):
                    turn.clarify[prompt["prompt_id"]] = turn.generation
                    turn.push("clarify.request", _voice_live=False, request_id=prompt["prompt_id"], execution_generation=turn.generation,
                              question=str(prompt.get("question") or "")[:2000],
                              choices=[str(c)[:300] for c in (prompt.get("choices") or [])][:12],
                              multi_select=bool(prompt.get("multi_select")))
                    continue
                if (prompt.get("kind") == "approval" and prompt.get("prompt_id") and turn.generation is not None
                        and prompt.get("execution_generation") == turn.generation):
                    pid = prompt["prompt_id"]
                    turn.prompts[pid] = turn.generation
                    turn.push("approval.request", _voice_live=False, request_id=pid, execution_generation=turn.generation,
                              command=prompt.get("command") or "", description=prompt.get("description") or "",
                              choices=prompt.get("choices") or ["once", "deny"])
        else:
            params["session_id"] = turn.canonical_sid
            receipt = await _rpc(c, "prompt.submit", **params)
            _lat(turn, "prompt_submitted")
            if getattr(turn, "latency", None) is not None:
                turn.latency.receipt(receipt)
            turn.admission = receipt["admission_id"]
            turn.generation = receipt.get("execution_generation")
            following_queue = receipt.get("status") == "queued"
            if turn.journal:
                await asyncio.to_thread(turn.journal.admitted, turn)
                await asyncio.to_thread(bridge_media.discard, images)
                if receipt.get("status") == "terminal" and await _recover_gap(c, turn):
                    return
        turn.client = c
        extra = {"project_context": turn.workspace["summary"]} if (turn.workspace or {}).get("summary") else {}
        model_receipt = applied.get("model") or {}
        model_status = model_receipt.get("status") or ("applied" if model_receipt.get("revision") is not None else None)
        if getattr(turn, "lane_started", False):
            turn.lane_started = False  # a late voice-lane handoff: the phone already has this turn's run.started
        else:
            lane = {"lane": turn.lane_label} if getattr(turn, "lane_label", None) else {}  # only in voice lane `on`
            turn.push("run.started", requested=turn.choice, applied=model_status == "applied",
                      model_status=model_status, **extra, **lane)
        deadline = turn.started + 3 * 3600
        while time.time() < deadline:
            if turn.retired:
                return  # cancelled or replaced from the phone: whoever retired it already told the phone
            live = not backlog
            try:
                if backlog:
                    frame = backlog.popleft()
                    if frame is None:
                        if await _recover_gap(c, turn):
                            return
                        continue
                else:
                    frame = await asyncio.wait_for(c.events.get(), 20 if following_queue or turn.journal else 1800)
            except asyncio.TimeoutError:
                if not following_queue and not turn.journal:
                    raise
                await asyncio.to_thread(phone_context.refresh, turn)  # a queued turn may wait longer than a marker lives
                if await _recover_gap(c, turn):
                    return
                continue
            if isinstance(frame, BaseException):
                if turn.journal or following_queue:
                    # Both are durable in Hermes (a journaled send, or a queued admission in state.db):
                    # reconnect and pick the same admission back up instead of telling the phone it failed.
                    raise ConnectionError("Hermes disconnected before confirming the final receipt.")
                # The gateway connection died (restart, sleep, crash): nothing more will arrive here.
                turn.push("run.failed", error="Lost the connection to Hermes. The reply may still finish on "
                          "your Mac; pull down in the chat to refresh.")
                return
            if not isinstance(frame, dict):
                continue
            method = frame.get("method")
            p = frame.get("params") or {}
            pl = p.get("payload") if isinstance(p.get("payload"), dict) else {}
            if method and method != "event" and "id" in frame:
                # A server->client request (older surfaces). Approvals arrive as events below.
                if "clarify" in method:
                    turn.push("notice", text="Hermes asked a question it needs answered in the desktop app: "
                              + str(p.get("question") or p.get("prompt") or "")[:300])
                continue
            if p.get("session_id") and p["session_id"] != canonical:
                continue
            seq, epoch = p.get("seq"), p.get("replay_epoch")
            if isinstance(seq, int) and isinstance(epoch, str):
                if turn.gateway_cursor and epoch == turn.gateway_cursor[0] and seq <= turn.gateway_cursor[1]:
                    continue
                turn.gateway_cursor = epoch, seq
            # Only this turn's own frames: the session may run other turns (a desktop prompt, a queued
            # one ahead of ours) on the same subscription.
            admission = p.get("admission_id") or pl.get("admission_id")
            if turn.admission and admission and admission != turn.admission:
                continue
            if following_queue and not admission and (turn.generation is None or
                    p.get("execution_generation") != turn.generation) and p.get("type") != "session.replay_gap":
                continue
            if p.get("execution_generation") is not None:
                turn.generation = p["execution_generation"]
            _lat(turn, "first_event")
            t = p.get("type")
            if t in ("reasoning.delta", "thinking.delta"):
                _lat(turn, "first_reasoning")
            if t == "message.delta":
                turn.push("message.delta", _voice_live=live, delta=pl.get("text") or pl.get("delta") or "")
                if turn.unread_steers:
                    await asyncio.to_thread(check_steers, turn)
            elif t == "reasoning.delta":
                turn.push("reasoning.delta", delta=pl.get("text") or "")
            elif t == "thinking.delta" and pl.get("text"):
                turn.push("status", text=pl.get("text"))
            elif t in ("tool.start", "tool.started"):
                turn.push("tool.started", _voice_live=live, tool_name=_tool_name(pl), preview=_live_preview(pl)[:200])
                await asyncio.to_thread(check_steers, turn)  # a new step began: guidance sent earlier was read
            elif t in ("tool.complete", "tool.completed"):
                preview = pl.get("preview") if isinstance(pl.get("preview"), str) else ""
                turn.push("tool.completed", _voice_live=live, tool_name=_tool_name(pl),
                          ok=not pl.get("is_error") and not pl.get("error"),
                          preview="" if _tool_name(pl) in ("skill_manage", "skill_view") else " ".join(preview.split())[:160])
            elif isinstance(t, str) and t.startswith("subagent."):
                title = pl.get("title") or pl.get("goal") or pl.get("name") or "Background task"
                detail = pl.get("error") or pl.get("status") or ""
                turn.push("subagent", title=str(title)[:120],
                          state="done" if t.endswith("complete") else "running",
                          detail=" ".join(str(detail).split())[:160])
            elif t == "approval.request":
                pid, gen = pl.get("prompt_id"), pl.get("execution_generation", turn.generation)
                if pid:
                    turn.prompts[pid] = gen
                turn.push("approval.request", _voice_live=live, request_id=pid, execution_generation=gen,
                          command=pl.get("command") or "", description=pl.get("description") or "",
                          choices=pl.get("choices") or ["once", "deny"])
            elif t in ("approval.responded", "approval.resolved"):
                pid = pl.get("prompt_id")
                turn.prompts.pop(pid, None)
                turn.push("approval.resolved", request_id=pid)
            elif t == "clarify.request":
                # Answerable from the phone: the question with its choices, answered with clarify.respond.
                pid, gen = pl.get("prompt_id"), pl.get("execution_generation", turn.generation)
                if pid:
                    turn.clarify[pid] = gen
                    turn.push("clarify.request", _voice_live=live, request_id=pid, execution_generation=gen,
                              question=str(pl.get("question") or "")[:2000],
                              choices=[str(c)[:300] for c in (pl.get("choices") or [])][:12],
                              multi_select=bool(pl.get("multi_select")))
            elif t in ("clarify.settled", "clarify.responded", "clarify.resolved"):
                pid = pl.get("prompt_id")
                turn.clarify.pop(pid, None)
                turn.push("clarify.resolved", request_id=pid)
            elif t == "session.usage":
                _record_runtime(turn, pl.get("usage"))
                if getattr(turn, "latency", None) is not None:
                    turn.latency.usage(pl.get("usage"), True)
            elif t == "session.replay_gap":
                if await _recover_gap(c, turn):
                    return
                if turn.gateway_cursor and turn.admission:
                    raise ConnectionError("The session subscription needs replay.")
            elif t == "message.complete":
                if not pl.get("admission_id") and not pl.get("outcome") and not pl.get("status"):
                    continue  # an interim summary, not this turn's end
                if turn.unread_steers:
                    await asyncio.to_thread(check_steers, turn, True)
                    # The reply ended before a pause: Hermes sends leftover guidance as the next message.
                    for sid in list(turn.unread_steers):
                        turn.push("steer.carried", submission_id=sid)
                    turn.unread_steers.clear()
                await _capture(turn, {**pl, "admission_id": admission}, _outcome(pl))
                _settle(turn, pl, await _cost_after(turn))
                return
            elif t in ("error", "turn.failed"):
                turn.push("run.failed", error=pl.get("message") or pl.get("error") or "The turn failed.")
                return
        turn.push("run.failed", error="The turn ran too long without finishing.")

async def _drive(turn: Turn):
    try:
        if await _prepare_media(turn) == "cancelled":
            return
        # RPC acknowledgments can be lost after a durable write. Reopening the same
        # canonical session with the same native submission_id retrieves that write.
        delay = 1
        while True:
            try:
                await _drive_connection(turn)
                break
            except Exception as exc:
                unavailable = isinstance(exc, (OSError, asyncio.TimeoutError, EOFError)) or (
                    isinstance(exc, TurnError) and exc.code == 503
                ) or type(exc).__name__ in ("ConnectionClosed", "ConnectionClosedError", "ConnectionClosedOK",
                                             "GatewayClientError", "GatewayUnavailableError")
                durable = turn.journal or turn.admission is not None
                if not durable or not unavailable:
                    raise
                if turn.retired:
                    break
                if time.time() - turn.started > 3 * 3600:
                    turn.push("run.failed", error="The receipt is unavailable. Check the saved chat before sending again.")
                    break
                turn.client = None
                turn.push("status", text="Reconnecting to Hermes… your message is saved on your Mac."
                          if not turn.journal else "Reconnecting to your original send…")
                await asyncio.sleep(delay)
                delay = min(60, delay * 2)
    except asyncio.TimeoutError:
        turn.push("run.failed", error="Hermes went quiet for 30 minutes; check the chat on your Mac.")
    except TurnError as e:
        turn.push("run.failed", error="Hermes couldn't process this project turn." if turn.workspace else str(e))
    except Exception as e:  # never leave the phone hanging
        turn.push("run.failed", error="Hermes couldn't process this project turn." if turn.workspace else
                  "%s: %s" % (type(e).__name__, str(e)[:300]))
    finally:
        turn.client = None
        phone_context.clear(turn)
        ws = turn.workspace
        if ws and not turn.captured:
            turn.captured = True
            try:
                ws["store"].discard_output(ws["output_dir"])
            except Exception:
                pass
        try:
            if turn.journal and turn._terminal:
                # Native images were copied by Hermes at admission. Anything handed over by path (photos past
                # Hermes's 10, originals, files) lives in attachments/mobile and must outlive the turn, so a later
                # message can still refer to it; `prune` drops it after HERMES_MOBILE_ATTACHMENT_DAYS.
                await asyncio.to_thread(bridge_media.discard, bridge_media.transient(turn.media, turn.home))
                await asyncio.to_thread(turn.journal.terminal, turn, turn._terminal)
        finally:
            turn.finish()


# Contenders keep their lock alive while waiting. Idle chat/submission keys disappear.
_admission_locks = weakref.WeakValueDictionary()
_admission_registry_lock = threading.Lock()


def _admission_lock(key):
    with _admission_registry_lock:
        lock = _admission_locks.get(key)
        if lock is None:
            lock = threading.Lock()
            _admission_locks[key] = lock
        return lock


def start_turn(profile, home, sid, text, choice, workspace=None, device_id=None, *, prepare_voice=None) -> Turn:
    purge()
    with _admission_lock((profile, sid)), TURNS_LOCK:
        busy = [t for t in TURNS.values() if t.sid == sid and t.profile == profile and not t.done]
        if busy:
            raise TurnError("This chat is still working on the last message.", 409)
        turn = Turn(profile, home, sid, text, clean_choice(choice), workspace)
        turn.device_id = device_id  # before it runs: the phone-turn marker names the phone that sent it
        if prepare_voice:
            prepare_voice(turn)
        bridge_lane.end_drafts(turn)  # a send ends the open voice drafts in its chat (this path never adopts one)
        TURNS[turn.id] = turn
    asyncio.run_coroutine_threadsafe(_drive(turn), LOOP)
    return turn


@functools.lru_cache(maxsize=8)
def primary_journal(directory):
    return bridge_receipts.Journal(directory)


def restored_turn(row, home, journal, restore_workspace):
    metadata = json.loads(row["workspace"] or "null")
    workspace = restore_workspace(metadata, row["profile"], row["sid"]) if metadata else None
    turn = Turn(row["profile"], home, row["sid"], "", json.loads(row["choice"]), workspace)
    turn.id = row["id"]
    turn.media = json.loads(row["media"] or "[]")
    turn.submission = turn.id[5:]
    turn.journal, turn.restored = journal, True
    turn.started, turn.steered = row["started"], bool(row["steered"])
    turn.prepared = row["canonical"] is not None
    turn.canonical_sid = row["canonical"] or turn.sid
    if "runtime" in row.keys() and row["runtime"] is not None:
        turn.runtime = json.loads(row["runtime"])
    turn.admission, turn.generation, turn.frozen_text = row["admission"], row["generation"], row["prompt"]
    if row["terminal"]:
        marker = json.loads(row["terminal"])
        turn.notified = True  # an outcome replayed after a bridge restart is not news
        turn.push(marker["event"], **({"error": marker["error"]} if marker.get("error") else {}))
        turn.finish()
    elif "lane" in row.keys() and row["lane"] == "fast":
        # A fast voice-lane reply (bridge_lane) cut by a bridge restart. Its words went to the lean model, never to
        # Hermes, and he may have heard part of the answer: driving them now as an agent turn would answer one send
        # twice. End it; he says it again.
        turn.push("run.failed", error=bridge_lane.RESTART_ERROR)
        journal.terminal(turn, {"event": "run.failed"})
        turn.finish()
    else:
        turn.push("turn.restored")
    with TURNS_LOCK:
        TURNS[turn.id] = turn
    if not turn.done:
        asyncio.run_coroutine_threadsafe(_drive(turn), LOOP)
    return turn


def match_receipt(profile, sid, text, request, directory):
    """Read-only confirmation of the exact durable send, even after media cleanup."""
    try:
        turn_id = "turn_" + uuid.UUID(str(request.get("submission_id"))).hex
    except ValueError:
        raise TurnError("Invalid submission ID.") from None
    manifest = request.get("manifest")
    if not isinstance(manifest, list) or not 1 <= len(manifest) <= bridge_media.MAX_ITEMS:
        raise TurnError("Invalid attachment manifest.")
    frames = []
    for item in manifest:
        if not isinstance(item, dict) or any(not isinstance(item.get(k), str) for k in ("filename", "mime", "sha256")):
            raise TurnError("Invalid attachment manifest.")
        frames.append((item["filename"], item["sha256"], None, item["mime"]))
    row = primary_journal(directory).get(turn_id)
    if row is None or row["media_types"] is None:
        # Older receipts omitted image/video types from their fingerprint. Use
        # the original validated upload path when those types cannot be proved.
        raise TurnError("No media receipt available.", 404)
    digest = bridge_receipts.fingerprint(profile, sid, text, clean_choice(request), request.get("project_context"), frames)
    if row["fingerprint"] != digest or json.loads(row["media_types"]) != [frame[3] for frame in frames]:
        raise TurnError("This submission ID belongs to a different send.", 409)
    return {"turn_id": turn_id}


def start_primary(profile, home, sid, text, choice, submission, project, directory, prepare, restore_workspace,
                  attachments=None, video_consent=False, device_id=None, *, allow_queue=False, prepare_voice=None):
    try:
        id = "turn_" + uuid.UUID(str(submission)).hex
    except (TypeError, ValueError):
        raise TurnError("A stable submission UUID is required.")
    choice = clean_choice(choice)
    # An MP4 is a video-analysis clip only when the phone asked for one (video_consent). Otherwise it is a plain
    # video file, like a .mov, and the agent decides how to watch it. Refusing it because this bot's model has no
    # native video meant screen recordings could not be sent at all.
    consented = video_consent is True
    try:
        frames = bridge_media.decode(attachments, clips=consented)
    except bridge_media.MediaError as exc:
        raise TurnError(str(exc)) from None
    clip = bool(consented and frames and frames[0][3] == bridge_media.MP4)
    digest = bridge_receipts.fingerprint(profile, sid, text, choice, project, frames)
    journal = primary_journal(directory)
    # Probe outside the global admission lock. A retry of an existing request
    # still recovers its original receipt if the profile later disables video.
    if clip and journal.get(id) is None and not bridge_media.video_supported(home):
        raise TurnError("This bot cannot analyze video clips. Send reviewed frames instead.")
    purge()
    # Always take submission then chat. Disk staging and SQLite commits must not
    # block unrelated sends, stop/steer lookups, or a different phone's live list.
    with _admission_lock(id), _admission_lock((profile, sid)):
        existing = journal.get(id)
        if existing:
            if (existing["fingerprint"] != digest or
                    existing["media_types"] is not None and json.loads(existing["media_types"]) != [frame[3] for frame in frames]):
                raise TurnError("This submission ID belongs to a different send.", 409)
            return get_turn(id) or restored_turn(existing, home, journal, restore_workspace)
        with TURNS_LOCK:
            # Scheduled prompts may join Hermes's durable queue. Don't overtake a local send that
            # hasn't reached the gateway yet; the scheduler will retry that short race.
            if any(t.profile == profile and t.sid == sid and not t.done and (not allow_queue or t.admission is None)
                   for t in TURNS.values()):
                raise TurnError("This chat is still working on the last message.", 409)
        ws = prepare()
        turn = Turn(profile, home, sid, text, choice, ws)
        turn.id, turn.submission, turn.journal = id, id[5:], journal
        turn.device_id = device_id  # before it runs: the phone-turn marker names the phone that sent it
        try:
            turn.media = transcribe_media(bridge_media.stage(frames, home) if clip else _video_files(bridge_media.stage(frames, home)), home)
            journal.create(turn, digest, _turn_text(turn))
        except BaseException:
            bridge_media.discard(turn.media)
            if ws:
                ws["store"].discard_output(ws["output_dir"])
            raise
        if prepare_voice:
            prepare_voice(turn)
        with TURNS_LOCK:
            TURNS[id] = turn
        # Mode `off` (the default) drives at once, as before. The fast voice lane (bridge_lane) may answer a spoken
        # turn itself and drives the same turn only when the words need the agent.
        bridge_lane.begin(turn, media=bool(frames), drive=functools.partial(_schedule_drive, turn))
        return turn


def _schedule_drive(turn):
    asyncio.run_coroutine_threadsafe(_drive(turn), LOOP)


def recover_primary(directory, profile_home, restore_workspace):
    journal = primary_journal(directory)
    # A phone can restore a staged send after months offline. Its UUID must still resolve to
    # the original outcome; terminal() already removes the prompt, workspace and media.
    for row in journal.pending():
        with _admission_lock(row["id"]), _admission_lock((row["profile"], row["sid"])):
            if get_turn(row["id"]) is not None:
                continue
            try:
                restored_turn(row, profile_home(row["profile"]), journal, restore_workspace)
            except Exception as error:
                # TurnError: a project grant or identity was withdrawn, so never revive its context.
                # Anything else (workspace storage offline, a damaged row) fails this one send. Letting
                # it escape would stop the bridge at startup and loop under its supervisor.
                if not isinstance(error, TurnError):
                    print("Could not recover send %s: %s" % (row["id"], type(error).__name__), file=sys.stderr, flush=True)
                try:
                    turn = Turn(row["profile"], profile_home(row["profile"]), row["sid"], "", {})
                    turn.id = row["id"]
                    bridge_media.discard(json.loads(row["media"] or "[]"))
                    journal.terminal(turn, {"event": "run.failed"})
                except Exception as nested:
                    print("Could not close send %s: %s" % (row["id"], type(nested).__name__), file=sys.stderr, flush=True)


def completed_primary(turn_id, directory, profile_home):
    with _admission_lock(turn_id):
        live = get_turn(turn_id)
        if live is not None:
            return live
        journal = primary_journal(directory)
        row = journal.get(turn_id)
        if row is not None and row["terminal"]:
            return restored_turn(row, profile_home(row["profile"]), journal, None)
    return None


def get_turn(turn_id) -> Turn | None:
    with TURNS_LOCK:
        return TURNS.get(turn_id)


def lane_chat_busy(profile, sid, submission=None):
    """For the fast voice lane's sink (bridge_lane_sink): whether this bridge has a turn going in the chat other than
    `submission`'s own. The same registry start_primary refuses a second send from."""
    with TURNS_LOCK:
        return any(t.profile == profile and t.sid == sid and not t.done and (submission is None or
                                                                            t.submission != submission)
                   for t in TURNS.values())


def live_turns():
    purge()
    with TURNS_LOCK:
        return [t.summary() for t in TURNS.values()]


def purge():
    now = time.time()
    with TURNS_LOCK:
        for k in [k for k, t in TURNS.items() if t.done and now - t.ended > 1800]:
            del TURNS[k]


def stop(turn: Turn):
    result = run(_interrupt(turn))
    phone_context.clear(turn)
    return result


async def _answer(turn, prompt_id, answer, generation):
    async def go(c):
        res = await _rpc(c, "clarify.respond", session_id=turn.canonical_sid, execution_generation=generation,
                         prompt_id=prompt_id, answer=answer)
        turn.clarify.pop(prompt_id, None)
        turn.push("clarify.resolved", request_id=prompt_id, answer=answer[:500])
        return res
    if turn.client is not None:
        return await go(turn.client)
    async with connect(turn.home) as c:
        await _resume(c, turn.canonical_sid)
        return await go(c)


def answer_clarify(turn: Turn, answer, prompt_id=None, generation=None):
    """Answer Hermes's question. Without an id, answers the one it's waiting on."""
    if not isinstance(answer, str):
        raise TurnError("Type an answer.")
    if not prompt_id:
        if not turn.clarify:
            raise TurnError("Hermes isn't waiting on a question.", 409)
        prompt_id = next(reversed(turn.clarify))
    gen = generation if generation is not None else turn.clarify.get(prompt_id, turn.generation)
    return run(_answer(turn, prompt_id, answer.strip()[:4000], gen))


def approve(turn: Turn, choice, prompt_id, generation=None):
    if not prompt_id:
        raise TurnError("Missing the approval's id.")
    gen = generation if generation is not None else turn.prompts.get(prompt_id, turn.generation)
    return run(_approve(turn, choice, prompt_id, gen))


_DELIVERED = ("completed", "steered", "steering")


async def _follow_up(turn, mode, text, submission, choice=None, frames=()):
    frames = list(frames or [])
    media_key = _frames_digest(frames)
    spoken = mode == "steer" and (choice or {}).get("spoken") is True
    steer_match = (text, media_key, True) if spoken else (text, media_key)
    choice = clean_choice(choice) if mode == "queue" else {}
    if choice.get("effort") and not choice.get("model"):
        raise TurnError("Select a model to set an effort for this queued message.")
    if mode == "queue":
        try:
            submission = uuid.UUID(str(submission)).hex
        except ValueError:
            raise TurnError("A stable submission ID is required.")
        with TURNS_LOCK:
            # A finished follower is only a memory: Hermes's own ledger decides a retry (a cancelled one must not
            # come back as "queued" from here).
            prior = next((t for t in TURNS.values() if t.profile == turn.profile and not t.done and
                          t.sid == turn.sid and t.submission == submission), None)
        if prior:
            if prior.text != text or prior.choice != choice or prior.media_key != media_key:
                raise TurnError("Submission ID already used for another message or runtime.", 409)
            return {"status": "queued", "turn_id": prior.id, "attachments": len(prior.media),
                    "admission_id": prior.admission}
    steer_id = None
    if mode == "steer" and submission is not None:
        try:
            steer_id = uuid.UUID(str(submission)).hex
        except ValueError:
            raise TurnError("Invalid steer submission ID.")
        prior = turn.steer_receipts.get(steer_id)
        if prior:
            if prior[0] != steer_match:
                raise TurnError("Submission ID already used for another steer.", 409)
            return await asyncio.shield(prior[1])
    client = turn.client
    if turn.done:
        raise TurnError("This turn is no longer accepting input. Refresh the conversation.", 409)
    if client is None:
        # Reconnecting to the gateway mid-reply: the turn is alive. A 503 makes the phone retry, not end the reply.
        raise TurnError("Reconnecting to Hermes. Your message is saved and goes in a moment.", 503)
    if mode == "steer":
        if turn.generation is None:
            raise TurnError("The gateway has not started this turn yet.", 409)
        async def steer(generation):
            if turn.journal and turn.workspace:
                # A lost steer acknowledgment must never allow mixed project output to be captured.
                await asyncio.to_thread(turn.journal.suppress_capture, turn)
                turn.steered = True
            staged = await asyncio.to_thread(lambda: transcribe_media(_video_files(bridge_media.stage(frames, turn.home)), turn.home)) if frames else []
            staged, caps = await _prepare_follow_up(turn, staged, None, 15)
            try:
                aside = {"voice_aside": {"spoken": True, "mode": "chained"}} if spoken else {}
                result = await _rpc(client, "session.steer", session_id=turn.canonical_sid,
                                    text=(text + _media_notes(staged, images_by_path=True, caps=caps)).strip(),
                                    execution_generation=generation, **aside)
            except BaseException:
                await asyncio.to_thread(bridge_media.discard, staged)
                raise
            if result.get("status") != "queued":
                await asyncio.to_thread(bridge_media.discard, staged)
                raise TurnError("Hermes declined this instruction. You can send it as the next turn.", 409)
            # Staged files stay on disk: the steered agent reads them by path later in this turn.
            turn.steered = True  # the answer may now blend a second instruction: never captured as project output
            turn.unread_steers[steer_id or uuid.uuid4().hex] = (steer_key(text), time.time())
            return {"status": "steer_accepted", "execution_generation": generation, "attachments": len(staged),
                    "picked_up": False}

        if steer_id is None:
            return await steer(turn.generation)
        delivery = asyncio.create_task(steer(turn.generation))
        turn.steer_receipts[steer_id] = (steer_match, delivery)

        def forget_failure(task, key=steer_id):
            # Only a delivered guide is a receipt; a failed one stays retryable under the same id.
            if task.cancelled() or task.exception() is not None:
                turn.steer_receipts.pop(key, None)
        delivery.add_done_callback(forget_failure)
        return await asyncio.shield(delivery)

    staged = await asyncio.to_thread(lambda: transcribe_media(_video_files(bridge_media.stage(frames, turn.home)), turn.home)) if frames else []
    staged, caps = await _prepare_follow_up(turn, staged, choice, 30)
    if caps:
        staged += await asyncio.to_thread(attach_sheets, turn.home, staged, caps)
    images = [m for m in staged if _sent_natively(m)]
    runtime = _admission_runtime(choice)
    if runtime:
        change = _real_change(choice, await asyncio.to_thread(_session_setting, turn.home, turn.canonical_sid, turn.sid))
        if not change.get("model") and not change.get("effort"):
            runtime = {}  # the chat already runs this pick; re-resolving it at the turn could only fail it
    params = {"session_id": turn.canonical_sid, "text": (text + _media_notes(staged, caps=caps)).strip(),
              "submission_id": submission, **runtime}
    if images:
        params["attachments"] = [{"path": m["path"], "mime": m["mime"]} for m in images]
    # The queued message is a phone turn of its own: mark it before Hermes can start it. Its Turn object only
    # exists once admitted, so the marker starts on a holder the Turn adopts below.
    marker = phone_context.Holder(turn.home, turn.device_id, "q_" + submission)
    await asyncio.to_thread(phone_context.mark, marker, turn.sid, turn.canonical_sid)
    try:
        receipt = await _rpc(client, "prompt.submit", **params)
    except BaseException:
        phone_context.clear(marker)
        await asyncio.to_thread(bridge_media.discard, staged)
        raise
    admission = receipt.get("admission_id")
    if not admission or receipt.get("status") not in ("queued", "started", "terminal"):
        phone_context.clear(marker)
        await asyncio.to_thread(bridge_media.discard, staged)
        raise TurnError("Hermes could not confirm admission. Check the chat before retrying.", 409)
    if receipt.get("status") == "terminal" and receipt.get("outcome") and receipt["outcome"] not in _DELIVERED:
        # Hermes's idempotency handed back an earlier, cancelled admission under this id: nothing was queued now.
        phone_context.clear(marker)
        await asyncio.to_thread(bridge_media.discard, staged)
        raise TurnError("submission_reused: this message was cancelled earlier under the same id. "
                        "Send it again as a new message.", 409)
    # The gateway copies native images at admission (as for a first send); other files are read by path later.
    await asyncio.to_thread(bridge_media.discard, images)
    # Look up and insert under one hold of TURNS_LOCK, and never await while holding it: it is a plain lock on the
    # loop's one thread, so another coroutine taking it during an await blocked the loop and froze the whole engine.
    with TURNS_LOCK:
        raced = next((t for t in TURNS.values() if t.admission == admission and t.profile == turn.profile
                      and t.sid == turn.sid), None)
        if raced is None:
            queued = Turn(turn.profile, turn.home, turn.sid, text, choice)
            queued.media_key = media_key
            queued.media = list(staged)
            queued.canonical_sid = turn.canonical_sid
            queued.admission = admission
            queued.submission = submission
            queued.device_id = turn.device_id  # a queued turn is credited to whoever sent the turn it follows
            phone_context.adopt(queued, marker)
            if receipt.get("status") == "started":
                queued.generation = receipt.get("execution_generation")
            TURNS[queued.id] = queued
    if raced:
        if raced.phone_key != marker.phone_key:
            phone_context.clear(marker)  # the Turn already following this admission keeps its own marker
        await asyncio.to_thread(bridge_media.discard, [m for m in staged if m not in images])
        return {"status": "queued", "turn_id": raced.id, "attachments": len(raced.media), "admission_id": admission}
    asyncio.create_task(_drive(queued))
    return {"status": "queued", "turn_id": queued.id, "attachments": len(staged), "admission_id": admission}


async def _slash(home, sid, command):
    async with connect(home) as client:
        snapshot = await _resume(client, sid)
        canonical = snapshot.get("session_id") or sid
        return await _rpc(client, "slash.exec", session_id=canonical, command=command)


def run_slash(home, sid, command):
    """Run a Hermes slash command on this chat. The phone displays the result; it does not interpret it."""
    if not isinstance(command, str) or not command.startswith("/") or len(command) > 4000:
        raise TurnError("Type one slash command, like /learn or /status.")
    try:
        return run(_slash(home, sid, command.strip()), timeout=180)
    except TimeoutError:
        raise TurnError("That command is still running on your Mac. Check the chat in a moment.", 504)


def reload_skills(home, profile):
    async def go():
        async with connect(home) as client:
            return await _rpc(client, "skills.reload", profile=profile)
    return run(go(), timeout=30)


def steer_key(text):
    """What a steer row is matched by: its first words, spacing and case ignored (Hermes wraps the text)."""
    return " ".join(str(text or "").lower().split())[:120]


def check_steers(turn, force=False):
    """Tell the phone which guidance Hermes has read. One small indexed query on this chat's rows, only while
    something is unread, at most every 1.5 s, and only when the stream shows Hermes moving (no idle polling)."""
    if not turn.unread_steers:
        return
    now = time.time()
    if not force and now - turn.steer_checked < 1.5:
        return
    turn.steer_checked = now
    since = min(at for _, at in turn.unread_steers.values()) - 5
    sids = {s for s in (turn.sid, turn.canonical_sid) if s}
    try:
        uri = (Path(turn.home) / "state.db").resolve().as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True, timeout=0.2)) as db:
            # The chat and any continuation it was compressed into since the steer.
            kids = [r[0] for r in db.execute(
                "SELECT id FROM sessions WHERE parent_session_id IN (%s) AND started_at >= ?" % ",".join("?" * len(sids)),
                (*sids, since))]
            ids = list(sids) + kids
            rows = db.execute(
                "SELECT content, timestamp FROM messages WHERE session_id IN (%s) AND role = 'user' "
                "AND display_kind = 'steer' AND timestamp >= ?" % ",".join("?" * len(ids)), (*ids, since)).fetchall()
    except (OSError, ValueError, sqlite3.Error):
        return
    seen = [(steer_key(c), ts) for c, ts in rows]
    for sid, (key, at) in list(turn.unread_steers.items()):
        hit = next((ts for body, ts in seen if key and key in body), None)
        if hit is not None:
            del turn.unread_steers[sid]
            turn.push("steer.picked_up", submission_id=sid, at=hit)


def _live_preview(pl):
    name = _tool_name(pl)
    if name in ("skill_manage", "skill_view"):
        import bridge_transcript
        return bridge_transcript.skill_preview(name, pl.get("args") or pl.get("arguments") or pl.get("input"))
    return str(pl.get("preview") or "")


async def session_activity(home, sid, epoch, sequence):
    """Read the canonical replay without subscribing, responding or resuming a chat."""
    async with connect(home) as client:
        async def read(epoch, seq):
            return await _rpc(client, "session.events.since", session_id=sid, last_sequence=seq,
                              **({"replay_epoch": epoch} if epoch else {}))
        page = await read(epoch, sequence)
        if page.get("snapshot_required"):
            page = await read(page["replay_epoch"], 0)
        gap = bool(page.get("snapshot_required"))
        if gap:
            # The ring lost its prefix. Recover recent retained work when possible.
            page = await read(page["replay_epoch"], max(0, page["last_sequence"] - 32))
    rows = []
    for frame in page.get("events", []):
        if frame.get("session_id") != sid:
            continue
        payload = frame.get("payload") or {}
        kind = frame.get("type")
        label = None
        if kind in ("tool.start", "tool.started"):
            name = _tool_name(payload)
            label = (_live_preview(payload) if name in ("skill_view", "skill_manage") else "") or name
        elif kind == "message.complete":
            label = "Reply updated"
        if label:
            rows.append({"seq": frame["seq"], "label": label[:200]})
    return {"epoch": page["replay_epoch"], "sequence": page["last_sequence"], "rows": rows[-100:],
            "gap": gap,
            "pending": bool(page.get("open_requests"))}


def follow_up(turn, mode, text, submission=None, choice=None, attachments=None):
    """Queue the next message or steer the running reply. Either may carry files: a queued message sends
    images natively and files by path; a steer (text-only in Hermes) hands every file over by path.
    While Hermes is waiting on a question, a text reply is the answer: people just reply, like in any chat."""
    text = text.strip() if isinstance(text, str) else ""
    # Only a guide answers Hermes's open question. A queued "send next" message is its own turn: used as the answer
    # it vanished from the chat (the phone never got an admission for it).
    if turn.clarify and text and not attachments and mode == "steer":
        answer_clarify(turn, text)
        return {"status": "steer_accepted" if mode == "steer" else "queued", "turn_id": turn.id,
                "attachments": 0, "answered": True, "admission_id": None}
    frames = _follow_up_frames(attachments)
    if mode not in ("queue", "steer") or (not text and not frames):
        raise TurnError("Enter a message or attach a file to queue or steer.")
    return run(_follow_up(turn, mode, text, submission, choice, frames))


# ── The chat's queue, as Hermes holds it ─────────────────────────────────────────────────────────
# A queued message lives in the gateway's state.db (session_admissions), not in this bridge, so it
# survives a bridge restart, a gateway restart and the phone closing. These calls show and change
# that queue with Hermes's own verbs. When the gateway restarts mid-reply it marks that reply
# "unknown" and pauses the queue behind it until someone acknowledges the loss (resolve).

_QUEUE_REFUSALS = {
    "admission_started": (409, "Hermes already started that message, so it can't be changed now."),
    "not_found": (404, "That message is no longer in the queue."),
    "queue_full": (409, "The queue for this chat is full. Wait for a reply to finish."),
    # Hermes serves edit and guide only for text-only queued messages in an interactive chat. It is a
    # per-message refusal, not a version check: a message with files can only be removed.
    "unsupported_control": (409, "Hermes can't edit or guide this message: only text-only messages in a live chat "
                                 "can be. It runs as sent. Remove it to change it."),
    "session_idle": (409, "Hermes isn't replying right now, so there's nothing to guide. It will run as the next message."),
    "steer_unavailable": (409, "Hermes can't take guidance right now. It stays queued."),
    "stale_generation": (409, "That changed on your Mac a moment ago. Refresh and try again."),
    "admission_conflict": (409, "That edit was already used for another message."),
}


def _queue_error(exc):
    text = str(exc)
    for reason, (code, message) in _QUEUE_REFUSALS.items():
        if reason in text:
            return TurnError(message, code)
    return exc


def public_pending(snapshot):
    """The chat's queue for the phone: oldest first, with what each row can still do."""
    rows = []
    for r in snapshot.get("pending") or []:
        status = r.get("status")
        if status not in ("queued", "started", "unknown"):
            continue
        rows.append({
            "admission_id": r.get("admission_id"),
            "status": "steering" if r.get("steering") else status,
            "text": str(r.get("text") or "")[:4000],
            "sequence": r.get("sequence"),
            "execution_generation": r.get("execution_generation"),
            # Older gateways omit controls: cancel always works on a queued row, edit needs "replace".
            "can_edit": status == "queued" and "replace" in (r.get("controls") or []),
            "can_steer": status == "queued" and "steer" in (r.get("controls") or []),
            "can_cancel": status == "queued",
        })
    lost = next((r for r in rows if r["status"] == "unknown"), None)
    waiting = [r for r in rows if r["status"] == "queued"]
    return {"pending": rows, "paused": bool(lost and waiting), "lost": lost,
            "running": bool(snapshot.get("running"))}


async def _queue_state(home, sid):
    async with connect(home) as c:
        return public_pending(await _resume(c, sid))


QUEUE_READ_TIMEOUT = 30
# After a queue read finds the gateway unreachable or silent, later reads for that bot fail at once for this long.
# The phone polls every few seconds: without it each poll held a bridge thread and a new gateway connection for the
# whole timeout while Hermes restarted (bridge.log, 2026-11-29: 94 timed-out polls in two hours).
QUEUE_DOWN_SECONDS = 5
_QUEUE_LOCK = threading.Lock()
_QUEUE_FLIGHTS = {}  # (home, chat) -> the read in flight, shared by every poll that asks meanwhile
_QUEUE_DOWN = {}  # home -> monotonic retry time
_QUEUE_UNAVAILABLE = "Hermes is restarting or busy. Trying again in a few seconds."


def queue_state(home, sid):
    """Share each gateway read until its last waiter leaves."""
    key = (str(home), sid)
    with _QUEUE_LOCK:
        if time.monotonic() < _QUEUE_DOWN.get(key[0], 0):
            raise TurnError(_QUEUE_UNAVAILABLE, 503)
        if key in _QUEUE_FLIGHTS:
            future, waiters = _QUEUE_FLIGHTS[key]
        else:
            future = asyncio.run_coroutine_threadsafe(_queue_state(home, sid), LOOP)
            waiters = 0
        _QUEUE_FLIGHTS[key] = future, waiters + 1
    try:
        return future.result(QUEUE_READ_TIMEOUT)
    except Exception as exc:
        if not (isinstance(exc, (OSError, concurrent.futures.CancelledError))
                or type(exc).__name__ == "GatewayClientError" or isinstance(exc, TurnError) and exc.code == 503):
            raise
        with _QUEUE_LOCK:
            _QUEUE_DOWN[key[0]] = time.monotonic() + QUEUE_DOWN_SECONDS
        raise TurnError(_QUEUE_UNAVAILABLE, 503) from exc
    finally:
        with _QUEUE_LOCK:
            _, waiters = _QUEUE_FLIGHTS[key]
            if waiters == 1:
                del _QUEUE_FLIGHTS[key]
                if not future.done():
                    future.cancel()
            else:
                _QUEUE_FLIGHTS[key] = future, waiters - 1


def _followers(profile, sid, admission):
    with TURNS_LOCK:
        return [t for t in TURNS.values() if t.profile == profile and t.sid == sid
                and t.admission == admission and not t.done]


def admission_for_submission(home, submission):
    """(admission id, status) for a phone submission id, from Hermes's own admission journal, or (None, None)."""
    try:
        key = uuid.UUID(str(submission)).hex
        uri = (Path(home) / "state.db").resolve().as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True, timeout=0.5)) as db:
            row = db.execute("SELECT admission_id, status FROM session_admissions WHERE request_id = ? "
                             "ORDER BY seq DESC LIMIT 1", (key,)).fetchone()
        return (row[0], row[1]) if row else (None, None)
    except (ValueError, OSError, sqlite3.Error):
        return None, None


async def _queue_action(home, profile, sid, admission, action, text=None, submission=None):
    if admission.startswith("sub-"):
        # The phone took back a message it isn't sure reached the Mac: find it by the phone's own id.
        found, status = await asyncio.to_thread(admission_for_submission, home, admission[4:])
        if found is None:
            if action == "cancel":  # never arrived: nothing to take back
                return {"status": "absent", "admission_id": None, "queue": []}
            raise TurnError(_QUEUE_REFUSALS["not_found"][1], 404)
        if status not in (None, "queued", "pending", "unknown") and action == "cancel":
            raise TurnError(_QUEUE_REFUSALS["admission_started"][1], 409)
        admission = found
    async with connect(home) as c:
        snapshot = await _resume(c, sid)
        canonical = snapshot.get("session_id") or sid
        row = next((r for r in snapshot.get("pending") or [] if r.get("admission_id") == admission), None)
        if row is None:
            raise TurnError(_QUEUE_REFUSALS["not_found"][1], 404)
        try:
            if action == "cancel":
                result = await _rpc(c, "prompt.cancel", session_id=canonical, admission_id=admission)
            elif action == "edit":
                if not isinstance(text, str) or not text.strip():
                    raise TurnError("Type the new message, or cancel it instead.")
                try:
                    submission = uuid.UUID(str(submission)).hex
                except ValueError:
                    raise TurnError("A stable submission ID is required.")
                result = await _rpc(c, "prompt.replace_queued", session_id=canonical, admission_id=admission,
                                    submission_id=submission, text=text.strip())
            elif action == "steer":
                result = await _rpc(c, "prompt.steer_queued", session_id=canonical, admission_id=admission)
            elif action == "resolve":
                if row.get("status") != "unknown":
                    return {"status": row.get("status"), "admission_id": admission, "queue": public_pending(snapshot)}
                result = await _rpc(c, "prompt.resolve_unknown", session_id=canonical, admission_id=admission,
                                    execution_generation=row.get("execution_generation"))
            else:
                raise TurnError("Unknown queue action.", 404)
        except TurnError as exc:
            raise _queue_error(exc)
        after = public_pending(await _resume(c, sid))
    new = result.get("admission_id") if action == "edit" else None
    for t in _followers(profile, sid, admission):
        if action == "edit" and new:
            # Same reply bubble on the phone, now following the edited admission.
            t.admission, t.text, t.submission, t.frozen_text = new, text.strip(), submission, None
        elif action == "cancel" and result.get("status") == "terminal":
            phone_context.clear(t)
            t.retired = True
            t.push("run.cancelled", output="")
            t.finish()
    return {"status": result.get("status"), "outcome": result.get("outcome"),
            "admission_id": new or admission, "queue": after}


def queue_action(home, profile, sid, admission, action, text=None, submission=None):
    return run(_queue_action(home, profile, sid, admission, action, text, submission), timeout=60)
