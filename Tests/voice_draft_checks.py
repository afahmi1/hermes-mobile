"""Evidence readers, timings and per-case checks for Tests/VoiceDraftProbe.py. Every check reads both sides: the app's
own HMVoiceProbe lines (its session, transport and chat) and the bridge's records (requests, draft store, lean calls,
sink, gateway, audio frames, latency row, stored rows)."""
import json
import re
import statistics
from pathlib import Path

SEND = re.compile(r"^/m/chat/[^/]+/[^/]+/send(-once)?$")
DRAFT = re.compile(r"^/m/voice/sessions/[^/]+/draft$")
DRAFT_DELETE = re.compile(r"^/m/voice/sessions/[^/]+/draft/(vd_[0-9a-f]{16})$")
TIMING_KEYS = ("voiced_to_draft_post", "voiced_to_send", "voiced_to_send_arrival", "voiced_to_first_text",
               "voiced_to_first_pcm", "row_speech_end_to_send_ms", "row_first_text_ms", "row_first_pcm_ms",
               "row_draft", "row_lane")


def _jsonl(path):
    path = Path(path)
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def load(run):
    run = Path(run)
    app = []
    for line in (run / "app.log").read_text(errors="replace").splitlines():
        if "HMVoiceProbe {" in line:
            app.append(json.loads(line.split("HMVoiceProbe ", 1)[1]))
    rows = run / "rows.json"
    return {"app": app, "bridge": _jsonl(run / "events.jsonl"), "rows": json.loads(rows.read_text()) if rows.exists() else None,
            "latency": _jsonl(run / "state/diagnostics/voice-latency.jsonl"),
            "voice": _jsonl(run / "state/diagnostics/voice.jsonl"), "shadow": _jsonl(run / "state/voice-lane-shadow.jsonl")}


def app(e, kind):
    return [x for x in e["app"] if x["e"] == kind]


def bridge(e, kind):
    return [x for x in e["bridge"] if x["kind"] == kind]


def http(e, method, pattern):
    return [x for x in bridge(e, "http") if x["method"] == method and pattern.match(x["path"].split("?", 1)[0])]


def items(e, phase):
    found = [x["items"] for x in app(e, "items") if x["phase"] == phase]
    return found[-1] if found else []


def count(texts, needle):
    return sum(needle in text for text in texts)


def spoken(e):
    return [x["event"].get("spoken", "") for x in bridge(e, "audio_event") if x["event"].get("type") == "sentence_start"]


def row(e):
    return e["latency"][-1] if e["latency"] else {}


def counters(e):
    return e["voice"][-1] if e["voice"] else {}


def timing(e):
    """Milliseconds from the last scripted voiced frame (the app's clock) to each later point (both sides share the
    Mac's clock), and the bridge's own latency row."""
    voiced = app(e, "voiced")
    t0 = voiced[-1]["t"] if voiced else None
    sends = app(e, "send")
    arrival = http(e, "POST", SEND)
    posts = http(e, "POST", DRAFT)
    pcm = [x for x in bridge(e, "pcm") if arrival and x["t"] >= arrival[0]["arrived"]]
    first_pcm = pcm[0]["t"] if pcm else None
    texts = [x for x in bridge(e, "lean_first_text") if first_pcm is None or x["t"] <= first_pcm]
    r = row(e)

    def since(t):
        return None if t is None or t0 is None else round(t - t0)
    return {"voiced_to_draft_post": since(posts[-1]["arrived"]) if posts else None,
            "voiced_to_send": since(sends[0]["t"]) if sends else None,
            "voiced_to_send_arrival": since(arrival[0]["arrived"]) if arrival else None,
            "voiced_to_first_text": since(texts[-1]["t"]) if texts else None,
            "voiced_to_first_pcm": since(first_pcm),
            "row_speech_end_to_send_ms": r.get("speech_end_to_send_ms"),
            "row_first_text_ms": (r.get("ms") or {}).get("lane_first_text"),
            "row_first_pcm_ms": (r.get("ms") or {}).get("phone_first_pcm_written"),
            "row_draft": r.get("draft"), "row_draft_lead_ms": r.get("draft_lead_ms"), "row_lane": r.get("lane"),
            "row_recorded": r.get("lane_recorded")}


def _shown_once(e, reply, words):
    out = {}
    for phase in ("live", "reloaded"):
        texts = [x["text"] for x in items(e, phase) if x["kind"] == "assistant"]
        users = [x["text"] for x in items(e, phase) if x["kind"] == "user"]
        out["app: reply shown once (%s)" % phase] = (count(texts, reply) == 1, texts)
        out["app: words shown once (%s)" % phase] = (count(users, words) == 1, users)
    return out


def _common(e, reply, words, *, recorded=True, gateway=0):
    stored = e["rows"] or []
    replies = [r["content"] for r in stored if r["role"] == "assistant"]
    asked = [r["content"] for r in stored if r["role"] == "user"]
    out = _shown_once(e, reply, words)
    out["bridge: reply spoken once"] = (count(spoken(e), reply) == 1, spoken(e))
    out["bridge: gateway submits"] = (len([g for g in bridge(e, "gateway") if g["method"] == "prompt.submit"]) == gateway,
                                      [g.get("text") for g in bridge(e, "gateway") if g["method"] == "prompt.submit"])
    records = bridge(e, "record")
    out["bridge: sink records"] = (len(records) == (1 if recorded else 0) and all(r["ok"] for r in records), records)
    out["bridge: stored once"] = (count(replies, reply) == 1 and count(asked, words) == 1, stored)
    return out


def case_a(e, reply="Scripted reply to What time is it in Tokyo", words="What time is it in Tokyo"):
    posts, sends = app(e, "draft_post"), app(e, "send")
    named = sends[0]["draft"] if sends else None
    t = timing(e)
    out = {"app: one draft, its POST accepted": (len(posts) == 1 and len(app(e, "draft_posted")) == 1, posts),
           "app: the send names it": (bool(posts) and named == posts[0]["draft"], sends),
           "app: no DELETE": (not app(e, "draft_delete"), app(e, "draft_delete")),
           "bridge: draft POST ~350 ms into the pause": (t["voiced_to_draft_post"] is not None
                                                        and 300 <= t["voiced_to_draft_post"] <= 700, t),
           "bridge: send adopted it": ([u["used"] for u in bridge(e, "use")] == [True], bridge(e, "use")),
           "bridge: row draft used, lane fast, recorded": ((row(e).get("draft"), row(e).get("lane"),
                                                            row(e).get("lane_recorded")) == ("used", "fast", "yes"), row(e)),
           "app: counters 1 sent, 0 cancelled, 1 attached": (
               [counters(e).get(k) for k in ("drafts_sent", "drafts_cancelled", "drafts_attached")] == [1, 0, 1],
               {k: v for k, v in counters(e).items() if k.startswith("drafts")})}
    out.update(_common(e, reply, words))
    return out


def case_b(e):
    posts, deletes, sends = app(e, "draft_post"), app(e, "draft_delete"), app(e, "send")
    first = posts[0]["draft"] if posts else None
    cancelled = "Scripted reply to What time is it in Tokyo."
    seen = ([x["text"] for p in ("live", "reloaded") for x in items(e, p)] + spoken(e)
            + [r["content"] for r in e["rows"] or []])
    out = {"app: first draft DELETEd": (bool(first) and [d["draft"] for d in deletes] == [first], deletes),
           "bridge: DELETE arrived after its POST": (
               bool(http(e, "DELETE", DRAFT_DELETE)) and bool(http(e, "POST", DRAFT))
               and http(e, "DELETE", DRAFT_DELETE)[0]["arrived"] >= http(e, "POST", DRAFT)[0]["t"],
               [x["path"].rsplit("/", 1)[-1] for x in http(e, "DELETE", DRAFT_DELETE)]),
           "bridge: first draft's lean call cancelled": (bool(bridge(e, "lean_cancelled")), bridge(e, "lean_cancelled")),
           "app: the send names no draft or a new one": (bool(sends) and sends[0]["draft"] != first, sends),
           "nothing of the cancelled draft shown, spoken or stored": (count(seen, cancelled) == 0, cancelled)}
    out.update(_common(e, "Scripted reply to What time is it in Tokyo and in London", "What time is it in Tokyo and in London"))
    return out


def case_c(e):
    sends, posts, uses = app(e, "send"), app(e, "draft_post"), bridge(e, "use")
    out = {"app: a draft of the first words": (len(posts) == 1, posts),
           "app: the send carries the final words and names the open draft": (
               bool(sends) and bool(posts) and "Kyoto" in sends[0]["text"] and sends[0]["draft"] == posts[0]["draft"],
               sends),
           "app: no DELETE (the send ends it)": (not app(e, "draft_delete") and not http(e, "DELETE", DRAFT_DELETE),
                                                  app(e, "draft_delete")),
           "bridge: named draft taken, not used": ([u["used"] for u in uses] == [False], uses),
           "bridge: row draft mismatch": (row(e).get("draft") == "mismatch", row(e)),
           "nothing of the draft's reply anywhere": (count([x["text"] for x in items(e, "reloaded")] + spoken(e),
                                                           "in Tokyo") == 0, None)}
    out.update(_common(e, "Scripted reply to What time is it in Kyoto", "What time is it in Kyoto"))
    return out


def case_d(e):
    sends, uses = app(e, "send"), bridge(e, "use")
    texts = [x["text"] for p in ("live", "reloaded") for x in items(e, p)]
    out = {"app: draft sent and named": (len(app(e, "draft_post")) == 1 and bool(sends)
                                        and sends[0]["draft"] == app(e, "draft_post")[0]["draft"], sends),
           "bridge: draft decided handoff, send used it": ([(u["decision"], u["used"]) for u in uses] == [("handoff", True)],
                                                           uses),
           "bridge: row lane handoff, draft used": ((row(e).get("lane"), row(e).get("draft")) == ("handoff", "used"), row(e)),
           "bridge: one lean call (the draft's)": (len(bridge(e, "lean_call")) == 1, bridge(e, "lean_call")),
           "app: no lean reply or sentinel shown": (count(texts, "Scripted reply") + count(texts, "AGENT") == 0, texts)}
    out.update(_common(e, "Agent reply to:", "Can you remind me to call mom at noon", recorded=False, gateway=1))
    return out


def case_e(e):
    out = {"bridge: no draft route hit": (not http(e, "POST", DRAFT) and not http(e, "DELETE", DRAFT_DELETE), None),
           "app: no draft calls": (not app(e, "draft_post") and not app(e, "draft_delete"), None),
           "app: session made without drafts": ([s["drafts"] for s in app(e, "session")] == [False], app(e, "session")),
           "bridge: shadow lean call, row shadow_fast": (row(e).get("lane") == "shadow_fast" and len(e["shadow"]) == 1,
                                                         row(e)),
           "bridge: row has no draft field": ("draft" not in row(e), row(e))}
    out.update(_common(e, "Agent reply to:", "What time is it in Tokyo", recorded=False, gateway=1))
    return out


def case_f(e):
    sends = app(e, "send")
    out = {"app: Hold to talk session": ([s["talk_mode"] for s in app(e, "session")] == ["holdToTalk"], app(e, "session")),
           "app: no draft calls, send names none": (not app(e, "draft_post") and bool(sends) and not sends[0]["draft"],
                                                    sends),
           "bridge: no draft route hit": (not http(e, "POST", DRAFT), None),
           "bridge: row draft none, lane fast": ((row(e).get("draft"), row(e).get("lane")) == ("none", "fast"), row(e))}
    out.update(_common(e, "Scripted reply to What time is it in Tokyo", "What time is it in Tokyo"))
    return out


CHECKS = {"a": case_a, "b": case_b, "c": case_c, "d": case_d, "e": case_e, "f": case_f}


def table(summary):
    lines = ["run | voiced->send | ->send arrives | ->first lean text | ->first PCM | row: draft lane lead",
             "--- | --- | --- | --- | --- | ---"]
    groups = {}
    for name, r in summary.items():
        if not name.startswith("m"):
            continue
        lines.append("%s | %s | %s | %s | %s | %s %s %s" % (name, r["voiced_to_send"], r["voiced_to_send_arrival"],
                     r["voiced_to_first_text"], r["voiced_to_first_pcm"], r["row_draft"], r["row_lane"],
                     r.get("row_draft_lead_ms")))
        groups.setdefault(name.rsplit("-", 1)[0], []).append(r)
    for group, runs in groups.items():
        for key in ("voiced_to_send", "voiced_to_first_text", "voiced_to_first_pcm"):
            values = [r[key] for r in runs if r[key] is not None]
            if values:
                lines.append("%s %s: median %d, worst %d (n=%d)" % (group, key, statistics.median(values), max(values),
                                                                    len(values)))
    return "\n".join(lines)
