"""The fast voice lane's real ExchangeSink: a fast reply is written into the chat's Hermes transcript (contract v1.4,
"`on` is allowed only when the bridge can record the exchange"). Off unless HERMES_MOBILE_VOICE_LANE_RECORD=1.

What is written: one user row (his words) then one assistant row (the lean reply, what he heard), in one transaction,
each marked `display_metadata {"voice_lane": "fast", "model": <lane model>}` with a `message_uid` derived from the
send's submission id. Nothing else: no tool rows, no usage or cost, no title, no event to the gateway.

Proven on a scratch home before this was written (REPORT-n3a, scratch voice-sink/proof.py): the gateway reloads the
transcript every turn, so the next agent turn's model request holds the pair in order, cached agent or not; the phone's
and the desktop's pages show it; search, counters, compaction and branches handle it like any other rows. The store
does NOT deduplicate on message_uid, so a retry is caught here (the uids are looked up first).

How it stays safe beside the gateway: every agent turn holds the chat's durable turn lease (state.db
`session_turn_leases`) from its transcript load to its flush. The sink writes only while it holds that lease itself,
after checking that no agent turn is queued or running; a turn that starts meanwhile waits the few milliseconds and
then loads the transcript with the pair in it. Everything goes through Hermes's storage interface
(persistence_assembly), the store verbs hermes_state.SessionDB forwards to, never SQL. Not SessionDB itself: its
append_message writes one row per call (the pair must land in one transaction), it cannot take or release the turn
lease, and hermes_state is a compatibility module removed in v0.27.0. Hermes is imported lazily, so importing this
module costs nothing.
"""
import os
import threading
from contextlib import contextmanager

import bridge_lane

RECORD_ENV = "HERMES_MOBILE_VOICE_LANE_RECORD"
BUSY_STATUSES = frozenset({"queued", "started", "unknown"})  # an agent turn waiting, running or not yet resolved
LEASE_TTL = 15.0       # seconds; a crashed bridge's lease is reclaimed at once anyway (its pid is dead)
LEASE_PATIENCE = 0.5   # seconds to wait for state.db's write lock when taking the lease
RETRY_SCAN = 64        # newest rows searched for this send's uids before writing


def enabled(environ=None):
    env = os.environ if environ is None else environ
    return str(env.get(RECORD_ENV) or "").strip() == "1"


def uids(submission_id):
    """The rows' durable ids, from the send's submission id: a retried record finds them and writes nothing."""
    base = "voice-lane-%s" % submission_id
    return base + "-user", base + "-reply"


@contextmanager
def hermes_store(home):
    """A writable handle on the profile's state.db through Hermes's storage interface, closed after use. Never creates
    a state.db: a home without one has no chat to record into."""
    from pathlib import Path
    if not (Path(home) / "state.db").is_file():
        raise FileNotFoundError("no state.db in this profile")
    from persistence_assembly import open_persistence, profile_scope
    with open_persistence(profile_scope(home=Path(home))) as store:
        yield store


@contextmanager
def hermes_reader(home):
    """Hermes's read-only door on the profile's state.db, the one the bridge reads transcripts through."""
    from pathlib import Path
    path = Path(home) / "state.db"
    if not path.is_file():
        raise FileNotFoundError("no state.db in this profile")
    from persistence_assembly import open_persistence_reader
    with open_persistence_reader(path) as reader:
        reader.ready()
        yield reader


def _holder(submission_id):
    """The format Hermes's own turns use (pid=<n>[:pidns=<id>]:...), so a dead bridge's lease is reclaimed at once."""
    try:
        from process_identity import holder_namespace_token
        namespace = holder_namespace_token()
    except Exception:
        namespace = ""
    return "pid=%d%s:voice-lane=%s" % (os.getpid(), namespace, submission_id)


def _row_uid(row):
    uid = getattr(row, "message_uid", None)
    if uid is None and hasattr(row, "as_wire_row"):
        uid = row.as_wire_row().get("message_uid")
    return uid


class SessionExchangeSink(bridge_lane.ExchangeSink):
    """Records a fast reply's exchange in the chat's state.db. `bridge_busy(profile, sid, submission_id)` says whether
    the bridge runs another turn in that chat (bridge_turns.lane_chat_busy); `opener(home)` gives a writable store
    handle and `reader(home)` a read-only one (tests inject failures here). Neither method ever raises: any fault
    means "no"."""

    records = True  # `on` answers and voice drafts are offered (bridge_lane_drafts); can_record decides per chat

    def __init__(self, bridge_busy=None, opener=hermes_store, reader=hermes_reader):
        self.bridge_busy = bridge_busy or (lambda profile, sid, submission_id: False)
        self.opener, self.reader = opener, reader
        self.lock = threading.Lock()  # one write at a time from this bridge

    def _target(self, store, sid):
        """The session the gateway's next turn reads (its transcript load follows the compression tip), or None when
        the chat is missing or an agent turn is queued or running in it (an admission, or a live turn lease)."""
        if store.sessions.get(sid) is None:
            return None
        target = store.lineage.tip(sid) or sid
        chain = {sid, target, *store.lineage.resume_lineage_ids(target)}
        if store.admissions.has_pending(session_ids=sorted({sid, target}), statuses=BUSY_STATUSES):
            return None
        if chain & set(store.coordination.list_active_turn_lease_ids()):
            return None
        return target

    def can_record(self, chat, submission_id=None):
        """True only when the chat exists, the bridge runs no other turn in it, and Hermes has no agent turn queued or
        running there. Read-only: the bridge's usual read door, 4 ms warm, 10 ms on a first open (measured)."""
        try:
            if self.bridge_busy(chat.profile, chat.sid, submission_id):
                return False
            with self.reader(chat.home) as store:
                return self._target(store, chat.sid) is not None
        except Exception:
            return False

    def record(self, chat, submission_id, user_text, reply_text, model):
        """Write the user row then the assistant row, once per submission. False, with nothing written, when the chat
        went busy or anything failed; True when the pair is in the chat (now or by an earlier call)."""
        try:
            if not submission_id or not (user_text or "").strip() or not (reply_text or "").strip():
                return False
            with self.lock:
                if self.bridge_busy(chat.profile, chat.sid, submission_id):
                    return False
                with self.opener(chat.home) as store:
                    return self._write(store, chat.sid, submission_id, user_text, reply_text, model)
        except Exception:
            return False

    def _write(self, store, sid, submission_id, user_text, reply_text, model):
        from persistence.conversation.messages import NewMessage, TranscriptRead
        target = self._target(store, sid)
        if target is None:
            return False
        holder = _holder(submission_id)
        if not store.coordination.try_acquire_turn_lease(session_id=target, holder=holder, ttl_seconds=LEASE_TTL,
                                                         patience_s=LEASE_PATIENCE):
            return False  # an agent turn took the chat a moment ago: it owns the transcript now
        try:
            if store.admissions.has_pending(session_ids=sorted({sid, target}), statuses=BUSY_STATUSES):
                return False  # a turn was admitted while the lease was being taken: it goes first
            user_uid, reply_uid = uids(submission_id)
            recent = store.messages.read_transcript(target, TranscriptRead(latest=True, limit=RETRY_SCAN))
            if any(_row_uid(row) in (user_uid, reply_uid) for row in recent):
                return True  # a retry: the pair is already there
            meta = {"voice_lane": "fast", "model": str(model or "")}
            rows = [NewMessage.from_live({"role": "user", "content": user_text.strip(), "display_metadata": meta,
                                          "message_uid": user_uid}),
                    NewMessage.from_live({"role": "assistant", "content": reply_text.strip(), "display_metadata": meta,
                                          "message_uid": reply_uid})]
            store.messages.append_batch(target, rows, turn_lease_holder=holder, turn_lease_ttl_seconds=LEASE_TTL)
            return True
        finally:
            store.coordination.release_turn_lease(session_id=target, holder=holder)


def install(lane, bridge_busy, environ=None):
    """The bridge's wiring: with HERMES_MOBILE_VOICE_LANE_RECORD=1, `lane.SINK` becomes the recording sink and `on` can
    answer; otherwise nothing changes (the default sink refuses, so `on` acts as `shadow`). Returns the new sink."""
    if not enabled(environ):
        return None
    lane.SINK = SessionExchangeSink(bridge_busy=bridge_busy)
    return lane.SINK


def prewarm(environ=None):
    """Import Hermes's storage modules off the turn path (about 130 ms cold), only when recording is on."""
    def warm():
        try:
            import persistence_assembly  # noqa: F401
            import persistence.conversation.messages  # noqa: F401
            import process_identity  # noqa: F401
        except Exception:
            pass
    if enabled(environ) and bridge_lane.settings(environ).mode == "on":
        thread = threading.Thread(target=warm, daemon=True, name="voice-lane-sink-warm")
        thread.start()
        return thread
    return None


# By hand: list the fast exchanges recorded in a chat, or take one out. Never called by the bridge.

def _submission_of(uid):
    for end in ("-user", "-reply"):
        if uid.startswith("voice-lane-") and uid.endswith(end):
            return uid[len("voice-lane-"):-len(end)]
    return None


def pairs(home, sid):
    """The fast exchanges recorded in the chat's live transcript, oldest first: [(submission_id, words, reply)].
    Read-only."""
    from persistence.conversation.messages import TranscriptRead
    found = {}
    with hermes_reader(home) as store:
        target = store.lineage.tip(sid) or sid
        for row in store.messages.read_transcript(target, TranscriptRead()):
            wire = row.as_wire_row()
            submission = _submission_of(wire.get("message_uid") or "")
            if submission and (wire.get("display_metadata") or {}).get("voice_lane") == "fast":
                found.setdefault(submission, {})[wire.get("role")] = wire.get("content") or ""
    return [(sub, texts.get("user", ""), texts.get("assistant", "")) for sub, texts in found.items()]


def remove(home, sid, submission_id):
    """Take one recorded fast exchange out of the chat: both rows are marked rewound (Hermes's
    messages.deactivate_message; nothing is deleted), so the next agent turn, the phone and the desktop stop seeing
    them. Under the same turn lease as `record`: None, with nothing changed, while the chat is missing or an agent turn
    is queued or running. Otherwise the number of rows taken out (0: not in the live transcript)."""
    from persistence.conversation.messages import TranscriptRead
    with hermes_store(home) as store:
        target = SessionExchangeSink()._target(store, sid)
        if target is None:
            return None
        holder = _holder("remove-%s" % submission_id)
        if not store.coordination.try_acquire_turn_lease(session_id=target, holder=holder, ttl_seconds=LEASE_TTL,
                                                         patience_s=LEASE_PATIENCE):
            return None
        try:
            wanted = set(uids(submission_id))
            rows = [row.as_wire_row() for row in store.messages.read_transcript(target, TranscriptRead())]
            hits = [row for row in rows if row.get("message_uid") in wanted and row.get("active", True)]
            return sum(1 for row in hits if store.messages.deactivate_message(target, row["id"]))
        finally:
            store.coordination.release_turn_lease(session_id=target, holder=holder)


def main(argv=None):
    """`list SESSION` or `remove SESSION SUBMISSION`, with Hermes's interpreter (Bridge/hermes-python.sh)."""
    import argparse
    import sys
    parser = argparse.ArgumentParser(prog="bridge_lane_sink.py", description="Fast voice exchanges recorded in a chat.")
    parser.add_argument("action", choices=("list", "remove"))
    parser.add_argument("session", help="the chat's Hermes session id")
    parser.add_argument("submission", nargs="?", help="remove: the submission id `list` printed")
    parser.add_argument("--home", default=os.environ.get("HERMES_HOME") or os.path.expanduser("~/.hermes"),
                        help="the profile's Hermes home (default: HERMES_HOME, else ~/.hermes)")
    args = parser.parse_args(argv)
    if args.action == "list":
        for submission, words, reply in pairs(args.home, args.session):
            print("%s\t%s\t%s" % (submission, " ".join(words.split())[:60], " ".join(reply.split())[:60]))
        return 0
    if not args.submission:
        parser.error("remove needs the submission id that `list` printed")
    taken = remove(args.home, args.session, args.submission)
    if taken is None:
        print("not now: no such chat, or an agent turn is queued or running in it", file=sys.stderr)
        return 1
    print("took out %d row(s)" % taken)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
