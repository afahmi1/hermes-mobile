"""The cases `joined`, `deadmac` and `lostquestion` of Tests/StandbyProbe.py: the whole chain in the app, from the wake phrase
to the spoken reply, and what he hears when the Mac does not answer the wake, or does not take his question.

The app's own Standby runs, signed in to a scratch bridge (Tests/standby_bridge.py): the real detector and its models, the
real voice session and recognizer, chat, player and diagnostics. The microphone is a file (Tests/standby_recording.py), and
what the phone plays is mixed into it, because on a loudspeaker the phone hears itself. Another app is in front.
"""
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import time

import standby_recording as recording

ROOT = Path(__file__).resolve().parent.parent
SCRATCH = Path.home() / ".hermes/cache/scratch"
RATE = recording.RATE
EARCON = 5_760  # frames of "I heard you" at 24 kHz, which come first
CANNOT = 7_200  # and of "I heard you, but I can't"
SOON = 500  # milliseconds from the wake in which the player must have the first of them
ASLEEP = 30  # seconds from the first wake that the Mac of `deadmac` still answers nothing
LATE = 30  # seconds in which the Mac of `lostquestion`, awake again, must not get his lost question after all
STATES = ["arming", "listening", "conversation", "listening", "conversation", "listening"]
FLAGS = ["-HMStandbyJoined", "1", "-HMStandbyEcho", "0.5", "-hm.dataConsent", "YES", "-hm.aiConsent.providers", '("?")']
# What the recognizer writes for words of the questions, where it is not what was said, each with the reason.
MISHEARD = {
    # "weather like at London": the short "in" before London. Fed to the same model on the Mac, the first question came out
    # so from 28 of 133 starting points, up to 80 ms before or after the end of the phrase, and otherwise right. The
    # detector's end of the phrase moves by as much. The second question was right from all 133.
    "at": "in",
}

sys.path.insert(0, str(ROOT / "Bridge"))
from bridge_diagnostics import clean_standby  # noqa: E402


def words(text):
    return re.findall(r"[a-z0-9']+", text.lower())


def install_models(args):
    """The app's own places for the voice models and the wake models, filled from copies that are on this Mac."""
    data = Path(subprocess.run(["xcrun", "simctl", "get_app_container", args.udid, args.bundle, "data"],
                               check=True, capture_output=True, text=True).stdout.strip())
    voice = data / "Library/Application Support/Voice"
    for source, place in (("ctc", "WakeModels/ctc"), ("vad", "WakeModels/vad"), ("vad", "Models/vad"),
                          ("parakeet-eou", "Models/parakeet-eou")):
        if (voice / place).exists():
            continue
        assert (args.models / source).is_dir(), f"no copy of the {source} model in {args.models}"
        part = voice / (place + ".part")
        shutil.rmtree(part, ignore_errors=True)
        shutil.copytree(args.models / source, part)
        part.rename(voice / place)


def bridge_python():
    found = subprocess.run(["bash", "-c", 'source Bridge/hermes-python.sh; hermes_python; printf %s "$PY"'],
                           cwd=ROOT, capture_output=True, text=True).stdout
    assert found, "Hermes's own Python was not found (Bridge/hermes-python.sh)"
    return found


class Mac:
    """The scratch bridge, as its own process with its own home."""

    def __init__(self, run, python, *script):
        assert run.is_relative_to(SCRATCH), f"{run} must be inside {SCRATCH}: the scratch bridge writes nowhere else"
        self.run, home = run, run / "home"
        for part in (home / ".hermes", run / "state/markers", run / "tmp", run / "install-state"):
            part.mkdir(parents=True)
        env = {"PATH": "/usr/bin:/bin", "HOME": str(home), "HERMES_HOME": str(home / ".hermes"), "TMPDIR": str(run / "tmp"),
               "HERMES_MOBILE_STATE_DIR": str(run / "state"), "HM_PHONE_TURNS_DIR": str(run / "state/markers"),
               "HERMES_INSTALL_STATE_DIR": str(run / "install-state"), "HERMES_GATEWAY_LOCK_DIR": str(run / "tmp"),
               "XDG_STATE_HOME": str(home / "state"), "XDG_CONFIG_HOME": str(home / "config"), "XDG_CACHE_HOME": str(home / "cache"),
               "HM_PROBE_SCRATCH": str(SCRATCH), "HERMES_DISABLE_LAZY_INSTALLS": "1", "HERMES_MOBILE_TEST_LANE_MODEL": "unused",
               "HERMES_MOBILE_STANDBY": "1", "HERMES_API_PORT": "9", "PYTHONDONTWRITEBYTECODE": "1", "LANG": "en_US.UTF-8"}
        self.log = (run / "bridge.log").open("w")
        self.proc = subprocess.Popen([python, "-B", str(ROOT / "Tests/standby_bridge.py"), str(run), str(run.parent / "recording"), *script],
                                     env=env, stdout=self.log, stderr=subprocess.STDOUT)
        ready, end = run / "bridge.ready.json", time.monotonic() + 90
        while not ready.exists():
            if self.proc.poll() is not None or time.monotonic() > end:
                self.close()
                raise AssertionError(f"the scratch bridge did not start; see {run / 'bridge.log'}")
            time.sleep(0.1)
        found = json.loads(ready.read_text())
        ready.unlink()  # its token goes into the app's launch environment only
        self.app_env = {"SIMCTL_CHILD_HMServer": f"http://127.0.0.1:{found['port']}", "SIMCTL_CHILD_HMToken": found["token"]}

    def of(self, kind):
        lines = [json.loads(line) for line in (self.run / "events.jsonl").read_text().splitlines()]
        return [line for line in lines if line["kind"] == kind]

    @property
    def rows(self):
        kept = self.run / "state/diagnostics/standby.jsonl"
        return [json.loads(line) for line in kept.read_text().splitlines()] if kept.exists() else []

    def sleep(self):
        """From now on it takes connections, as the system does for it, and answers nobody."""
        self.proc.send_signal(signal.SIGSTOP)

    def wake(self):
        """It works again, and answers first what it was asked meanwhile, whether or not anybody still waits."""
        self.proc.send_signal(signal.SIGCONT)

    def close(self):
        if self.proc.poll() is None:
            self.wake()
            self.proc.send_signal(signal.SIGTERM)
            try:
                self.proc.wait(timeout=20)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
        self.log.close()

    @property
    def log_text(self):
        return (self.run / "bridge.log").read_text(errors="replace")


def system_log(args, since):
    """Everything the app and the libraries in it wrote to the system's log, the debug level included."""
    return subprocess.run(["xcrun", "simctl", "spawn", args.udid, "log", "show", "--style", "compact", "--info", "--debug",
                           "--start", time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(since)), "--predicate",
                           'process == "Hermes"'], capture_output=True, text=True, errors="replace").stdout


def conversations(text):
    """The app's console, cut at its own lines: for each conversation its wake, first sound, voice states, end, and frames
    played. A `sound` line also gets `frames`: how many the player had been given by then."""
    found, current = [], None
    for line in text.splitlines():
        if played := re.search(r"HMVoice played-back callback samples=(\d+)", line):
            if current is not None:
                current["frames"] += int(played[1])
        elif given := re.search(r"HMVoice buffer scheduled samples=(\d+)", line):
            if current is not None:
                current["given"] += int(given[1])
        elif made := re.search(r"HMStandby (\{.*\})\s*$", line):
            event = json.loads(made[1])
            if event["e"] == "wake":
                current = {"wake": event, "sounds": [], "voice": [], "given": 0, "frames": 0, "end": None}
                found.append(current)
            elif event["e"] == "sound" and current is not None:
                current["sounds"].append({**event, "frames": current["given"]})
            elif event["e"] == "voice" and current is not None:
                current["voice"].append(event)
            elif event["e"] == "conversation" and current is not None:
                current["end"], current["frames_by_end"] = event, current["frames"]
    return found


def first_sound(talk, name, need):
    """He hears at once that it heard him, and once. How many milliseconds after the wake the player had that sound."""
    sounds = talk["sounds"]
    need([sound["frames"] for sound in sounds] == [EARCON], name, "the first sound, by the app:", sounds)
    took = max((max(sound["ms"], sound["t"] - talk["wake"]["t"]) for sound in sounds), default=None)
    need(took is None or took <= SOON, name, "he heard nothing for", took, "ms after the wake")
    return took


def gave_up(talk, need):
    """The first conversation of `deadmac`: over when the Mac's eight seconds were, and he could hear that. Its times."""
    wake, end, name = talk["wake"], talk["end"], "the wake while the Mac slept:"
    need(end and (end["why"], end["turns"], end["sent"]) == ("not_ready", 0, False), name, "ended as", end)
    if not end:
        return {}
    took = {"by_the_clock_s": round((end["t"] - wake["t"]) / 1000, 2), "heard_s": round((end["at"] - wake["at"]) / RATE, 2),
            "reported_s": round(end["seconds"], 2)}
    need(7.5 <= took["by_the_clock_s"] <= 9.5, name, "gave up after", took["by_the_clock_s"], "s")
    need(abs(took["reported_s"] - took["by_the_clock_s"]) < 0.3, name, "says it took", took["reported_s"], "of", took["by_the_clock_s"], "s")
    # The microphone went on all the while.
    need(abs(took["heard_s"] - took["by_the_clock_s"]) < 1, name, "Standby's input delivered", took["heard_s"], "of", took["by_the_clock_s"], "s")
    need(not talk["voice"], name, "a voice session began:", talk["voice"])
    need(talk["frames"] == talk["frames_by_end"] == EARCON + CANNOT, name, "played", talk["frames_by_end"], "frames by its end and",
         talk["frames"], "in all, not", EARCON, "and", CANNOT)
    return took


def lost_question(talk, asked, over, mac, need):
    """The first conversation of `lostquestion`: it heard him and sent his question, and the Mac fell silent with it. `over`:
    when the Mac had been awake again for LATE seconds. Its times."""
    wake, end, name = talk["wake"], talk["end"], "the question the Mac never took:"
    need(end and (end["why"], end["turns"], end["sent"]) == ("error", 0, False), name, "ended as", end)
    lost, sending = mac.of("lost"), [event for event in talk["voice"] if event["s"] == "sending"]
    need(len(lost) == 1 and len(sending) == 1 and words(lost[0]["text"]) == asked, name, "it left the phone as", lost, sending)
    if not end or not lost or not sending:
        return {}
    took = {"handed_over_to_end_s": round((end["t"] - sending[0]["t"]) / 1000, 2),
            "handed_over_to_mac_s": round((lost[0]["t"] - sending[0]["t"]) / 1000, 2),
            "by_the_clock_s": round((end["t"] - wake["t"]) / 1000, 2), "reported_s": round(end["seconds"], 2)}
    need(7.5 <= took["handed_over_to_end_s"] <= 9.5, name, "over after", took["handed_over_to_end_s"], "s")
    need(abs(took["reported_s"] - took["by_the_clock_s"]) < 0.3, name, "says it took", took["reported_s"], "of", took["by_the_clock_s"], "s")
    need(talk["frames"] == talk["frames_by_end"] == EARCON + CANNOT, name, "played", talk["frames_by_end"], "frames by its end and",
         talk["frames"], "in all, not", EARCON, "and", CANNOT)
    # After that one request the Mac got nothing of it: no message, no draft, in any chat, until he asked something else.
    late = [line for line in mac.of("message") if line["t"] < over or words(line["text"]) == asked]
    need(not late, name, "a late copy reached the Mac:", late)
    took["watched_s"] = round((over - mac.of("awake")[0]["t"]) / 1000, 1) if mac.of("awake") else None
    need(took["watched_s"] and took["watched_s"] >= LATE, name, "the Mac was awake for only", took["watched_s"], "s before that was known")
    return took


def check(app, mac, args, marks, rules, check_batch, log, dead=False, lost=None):
    """Everything that has to hold, as (problems, what was measured). `at` in a line counts samples of the recording. `dead`:
    the Mac slept through the first wake, so the second question is his only message and gets the first reply. `lost`: the
    same, but it slept from his first question on, and this is when nothing of that could come any more."""
    problems, seconds = [], lambda samples: round(samples / RATE, 2)

    def need(ok, *what):
        if not ok:
            problems.append(" ".join(map(str, what)))

    console, lines = app.log.read_text(errors="replace"), app.lines
    talks, wakes = conversations(console), app.of("wake")
    messages, sent = mac.of("message"), {}
    for frame in mac.of("pcm"):
        sent[frame["session"]] = sent.get(frame["session"], 0) + frame["bytes"] // 2
    parts, measured = [marks["first"], marks["second"]], []
    alone = dead or lost  # only his second question was answered
    answered = [(2, 1)] if alone else [(1, 1), (2, 2)]  # the conversation, and which message and reply are its own

    need(app.states == STATES, "states", app.states)
    need(len(wakes) == 2, len(wakes), "wakes, not 2:", [seconds(wake["at"]) for wake in wakes])
    need(len(messages) == len(answered), len(messages), "messages, not", len(answered), [message["text"] for message in messages])
    need(len({message["chat"] for message in messages}) == 1, "the second question went to another chat")
    waited = gave_up(talks[0], need) if dead and talks else {}
    if lost and talks:
        waited = lost_question(talks[0], words(marks["questions"][0]), lost, mac, need)
    heard_after = [first_sound(talk, f"wake {number}:", need) for number, talk in enumerate(talks, 1)]
    echoed = (talks[0]["end"] or {}).get("echo_ms", 0) if alone and talks else 0
    # The voice player only plays: the one input is Standby's.
    players = re.findall(r"HMVoice engine started .* tap=(\w+)", console)
    need(players and set(players) == {"false"}, "voice players with a microphone of their own:", players)
    for number, order in answered:
        if len(talks) < number:
            continue
        part, talk, reply = parts[number - 1], talks[number - 1], marks["replies"][order - 1]
        wake, end, asked = talk["wake"], talk["end"], part["question"][1]
        late, name = seconds(wake["at"] - part["phrase"][1]), f"conversation {number}:"
        # The last sound of the phrase fades out: a look may end on the word some hundredths before the marked end.
        need(-0.2 <= late <= 1.5, name, "woke", late, "s after its phrase ended")
        need(end and (end["why"], end["turns"], end["sent"]) == ("silence", 1, True), name, "ended as", end)
        first = {}
        for event in talk["voice"]:
            first.setdefault(event["s"], event["at"])
        if len(messages) >= order:
            said, heard = words(marks["questions"][number - 1]), words(messages[order - 1]["text"])
            need([MISHEARD.get(word, word) for word in heard] == said, name, "sent", messages[order - 1]["text"])
            frames = sent.get(messages[order - 1]["voice"], 0)
            need(frames > 0 and talk["frames"] - EARCON == frames, name, "played", talk["frames"] - EARCON, "of", frames, "frames")
            need(frames == sum(piece["frames"] for piece in reply), name, "the reply came with", frames, "frames")
            echo = (end or {}).get("echo_ms", 0) - echoed
            echoed += echo
            need(echo > frames / 24 * 0.6, name, "the microphone heard only", echo, "ms of the phone's own sound")
        measured.append({"late_s": late, "score": round(wake["score"], 2), "variant": wake["variant"], "look_ms": wake["look_ms"],
                         "phrase_end_error_ms": round((wake["phrase_end"] - part["phrase"][1]) / 16),
                         **{f"{key}_s": seconds(first[state] - start) if state in first else None for key, state, start in
                            (("wake_to_listening", "listening", wake["at"]), ("question_to_sound", "speaking", asked))},
                         # When it came to the bridge, a new chat made for it included.
                         "question_to_sent_s": round((messages[order - 1]["t"] - wake["t"]) / 1000 + (wake["at"] - asked) / RATE, 2)
                         if len(messages) >= order else None,
                         "over_s": seconds(end["at"] - asked) if end else None})

    # The other talk fell on a Standby that listened all the while, looked at it, and stayed quiet.
    began, over = marks["talk"]
    changes = [event["at"] for event in app.of("state")]
    need(len(changes) > 4 and changes[3] < began and over + RATE < changes[4], "the other talk, from", seconds(began), "to", seconds(over),
         "s, was not heard while listening; the states changed at", [seconds(at) for at in changes])
    rows = [row for batch in app.of("batch") for row in batch["body"]["rows"]]
    looks = sum(row["looks"] for line in app.of("batch") for row in line["body"]["rows"]
                if row["e"] == "beat" and began + 5 * RATE < line["at"] < over + 10 * RATE)
    need(looks >= 5, "only", looks, "looks at the other talk")

    # One input, set up once, before it listened (P1 to P3).
    kinds = [(line["e"], line.get("s")) for line in lines]
    listening = kinds.index(("state", "listening")) if ("state", "listening") in kinds else len(kinds)
    need(len(app.of("input")) == 1, len(app.of("input")), "inputs were started")
    need(not [line for line in lines[listening:] if line["e"] == "session"], "the audio session was changed after it listened:",
         [line["call"] for line in lines[listening:] if line["e"] == "session"])
    if not args.front:
        need(all(line["app"] == "background" for line in lines if line["e"] in ("wake", "voice", "conversation")),
             "not all of it ran with another app in front")

    for batch in app.of("batch"):
        check_batch(batch["body"], rules)
        need(clean_standby(json.loads(json.dumps(batch["body"])), time.time()), "the bridge's cleaner refused", batch["body"])
    need(len(mac.rows) == len(rows), "the Mac kept", len(mac.rows), "of", len(rows), "rows")
    # The rows have no word for "not ready": it is an error, and may have a row beside it that says where.
    ends = [("error", 0) if alone else ("silence", 1), ("silence", 1)]
    need([row["sent"] for row in rows if row["e"] == "wake"] == [not alone, True], "wake rows", [row for row in rows if row["e"] == "wake"])
    talked = [row for row in rows if row["e"] == "conv"]
    need([(row["why"], row["turns"]) for row in talked] == ends, "conv rows", talked)
    need(not alone or waited and talked and abs(talked[0]["secs"] - waited["by_the_clock_s"]) <= 1, "his Mac cannot see how long he waited:", talked)
    odd = [row for row in rows if row["e"] not in ("arm", "wake", "conv", "beat") and not (dead and (row["e"], row.get("at")) == ("error", "conversation"))]
    need(not odd, "other rows:", odd)

    # Nothing he said before a wake is written down: not the talk anywhere, and not the phrase in what the phone writes.
    phone = {"console": console, "system log": log, "rows": json.dumps(rows + mac.rows)}
    need(len(log) > 1_000, "the system's log could not be read")
    for name, text in {**phone, "bridge log": mac.log_text, "bridge events": (mac.run / "events.jsonl").read_text()}.items():
        need(not (leaked := [word for word in marks["rare"] if word in text.lower()]), "words of the other talk in the", name + ":", leaked)
    for name, text in phone.items():
        need(marks["phrase"].lower() not in text.lower(), "the phrase is in the", name)
        # The question nobody answered is written down nowhere here.
        need(not alone or "weather" not in text.lower(), "his unsent question is in the", name)
    return problems, {"load": [round(value) for value in os.getloadavg()], "wake_to_first_sound_ms": heard_after,
                      **({"gave_up": waited} if alone else {}), "conversations": measured,
                      "looks_at_other_talk": looks, "taught": [
        {key: line[key] for key in ("usable", "spellings")} for line in app.of("taught")], "rows": len(rows),
        "session_calls": [line["call"] for line in app.of("session")]}


def joined(app, mac, args, marks, rules, check_batch, another_app, name="joined"):
    started, dead, lost = time.time(), name == "deadmac", None
    app.wait("teaching", lambda: app.of("taught"), 120)
    if not args.front:
        another_app(app)  # once it listens
    if dead:
        app.wait("first row on the Mac", lambda: mac.rows, 10)
        mac.sleep()
        assert not app.of("wake"), "the first wake came before the Mac slept"
        app.wait("wake while the Mac sleeps", lambda: app.of("wake"))
        time.sleep(ASLEEP)
        mac.wake()
    if name == "lostquestion":
        app.wait("question that the Mac gets and does not answer", lambda: mac.of("lost"))
        app.wait("end of that conversation", lambda: app.of("conversation"), 90)
        time.sleep(2)  # the Mac does not come back in the same moment
        mac.wake()
        app.wait("the Mac at work again", lambda: mac.of("awake"), 10)
        time.sleep(LATE + 1)
        lost = time.time() * 1000
        assert len(app.of("wake")) == 1, "the second wake came before it was known that nothing comes late"
    limit = marks["samples"] / RATE + 60
    # A state that is not on the way ends the wait at once: what follows could only be another failure.
    app.wait("both conversations", lambda: len(app.states) >= len(STATES) or app.states != STATES[:len(app.states)], limit)
    time.sleep(3)  # the last rows are on their way
    problems, measured = check(app, mac, args, marks, rules, check_batch, system_log(args, started - 5), dead, lost)
    (mac.run / "measured.json").write_text(json.dumps(measured, indent=1))
    assert not problems, "\n  ".join(["not as it should be:", *problems, json.dumps(measured)])
    return json.dumps(measured)
