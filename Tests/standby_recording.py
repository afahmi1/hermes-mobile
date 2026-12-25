#!/usr/bin/env python3
"""The recording that stands in for the microphone in the `joined` case of Tests/StandbyProbe.py, and everything said
around it, made with the Mac's own `say` voices. No audio is kept in the repo.

    Tests/standby_recording.py OUT

OUT/recording.wav  16 kHz mono: room tone, the phrase and question one in one breath, a pause long enough for the reply
                   and the ending, other talk without the phrase, the phrase, a short pause, question two, room tone.
OUT/takes/*.wav    the phrase alone five times, as he records it on the teaching screen.
OUT/reply-*.wav    24 kHz mono, what the Mac's voice answers. The second sentence of a reply starts with the wake phrase in
                   his own voice: if anything still listens to the phone's own sound, it wakes.
OUT/marks.json     where each of these is, in samples of recording.wav, and the words.
"""
import array
import json
from pathlib import Path
import random
import subprocess
import sys
import wave

RATE = 16_000
PHRASE = "Hey Prometheus"
HIS, OTHER = "Samantha", "Daniel"
QUESTIONS = ("what is the weather like in London today", "how many bones are in the human hand")
REPLIES = (("London is cloudy with light rain.", "Hey Prometheus is the phrase you picked."),
           ("There are twenty seven of them.", "Hey Prometheus, that was the last question."))
# Everyday talk near the phone. RARE are words of it that nothing else in the app or the test says.
TALK = ("The orchard needs pruning before the frost comes back.", "My cousin bought a purple canoe and a sack of walnuts.",
        "We could drive to Monterey if the tunnel is open again.", "Nobody remembered the saxophone, so the parade was quiet.",
        "The zucchini bread is cooling by the kitchen window.", "Somebody should return those bicycles on Thursday.")
RARE = ("orchard", "pruning", "cousin", "canoe", "walnuts", "monterey", "saxophone", "parade", "zucchini", "bicycles")
# Words a minute. He asks the first question in one breath with the phrase, and calls the phrase out, slower, before the
# second. The five takes are other speeds again; `say` has only so many (155 to 180 sound the same), so `build` checks that
# no take is a clip of the recording. With these, both phrases wake the detector at each of the 64 places in its voice
# frames where they can fall, with a stricter threshold than the app's too. Other speeds were missed at one or two of them.
PACE, CALL_PACE = 185, 150
TAKES = (175, 192, 205, 215, 225)
LEAD_IN, REPLY_PAUSE, TAIL = 12.0, 45.0, 45.0
SHORT_PAUSE = 0.7


def say(text, path, voice=HIS, words=None, rate=RATE):
    subprocess.run(["say", "-v", voice, "-r", str(words or PACE), "-o", str(path), "--file-format=WAVE",
                    f"--data-format=LEI16@{rate}", text], check=True)
    with wave.open(str(path)) as clip:
        assert (clip.getframerate(), clip.getnchannels(), clip.getsampwidth()) == (rate, 1, 2), path
        return array.array("h", clip.readframes(clip.getnframes()))


def save(path, samples, rate=RATE):
    with wave.open(str(path), "wb") as out:
        out.setparams((1, 2, rate, 0, "NONE", "not compressed"))
        out.writeframes(samples.tobytes())


def runs(samples, quiet_ms, loud=200):
    """(first, last) sample of every stretch of sound; one ends when `quiet_ms` of quiet follow it."""
    hop, found = RATE // 100, []
    for start in range(0, len(samples), hop):
        if max(map(abs, samples[start:start + hop]), default=0) <= loud:
            continue
        end = min(start + hop, len(samples))
        if found and start - found[-1][1] < quiet_ms * RATE // 1000:
            found[-1][1] = end
        else:
            found.append([start, end])
    return found


def cut(samples):
    """Without the silence `say` puts around a clip."""
    sound = runs(samples, 60)
    return samples[sound[0][0]:sound[-1][1]]


class Track:
    """Speech over room tone. A real microphone never delivers exact zeros, and Standby takes those for a stall."""

    def __init__(self):
        self.samples, self.rng = array.array("h"), random.Random(20261224)

    def quiet(self, seconds):
        self.samples.extend(self.rng.randrange(-24, 25) for _ in range(int(seconds * RATE)))

    def speech(self, clip):
        start = len(self.samples)
        self.samples.extend(max(-32768, min(32767, value + self.rng.randrange(-24, 25))) for value in clip)
        return start, len(self.samples)


def build(out):
    out = Path(out)
    (out / "takes").mkdir(parents=True)
    scratch = out / "clip.wav"
    phrase = cut(say(PHRASE, scratch))
    breath = cut(say(f"{PHRASE}, {QUESTIONS[0]}?", scratch))
    # `say` rests about 0.2 s at the comma. The phrase ends where that rest begins.
    end = runs(breath, 120)[0][1]
    assert abs(end - len(phrase)) < RATE // 10, f"no rest after the phrase: {end} against {len(phrase)}"

    marks: dict = {"rate": RATE, "phrase": PHRASE, "questions": QUESTIONS, "rare": RARE}
    track = Track()
    track.quiet(LEAD_IN)
    start, stop = track.speech(breath)
    marks["first"] = {"phrase": [start, start + end], "question": [start + end, stop]}
    track.quiet(REPLY_PAUSE)
    marks["talk"] = [len(track.samples)]
    for index, sentence in enumerate(TALK):
        # Two people talk: he himself, and somebody with him.
        track.speech(cut(say(sentence, scratch, voice=(OTHER, HIS)[index % 2])))
        track.quiet(0.6)
    marks["talk"].append(len(track.samples))
    assert marks["talk"][1] - marks["talk"][0] >= 20 * RATE, "less than twenty seconds of other talk"
    track.quiet(1.5)
    call = cut(say(PHRASE + "!", scratch, words=CALL_PACE))
    said = track.speech(call)
    track.quiet(SHORT_PAUSE)
    marks["second"] = {"phrase": said, "question": track.speech(cut(say(QUESTIONS[1] + "?", scratch)))}
    track.quiet(TAIL)
    marks["samples"] = len(track.samples)
    save(out / "recording.wav", track.samples)

    said_so_far = [phrase, call]
    for number, words in enumerate(TAKES, 1):
        take, clip = Track(), cut(say(PHRASE, scratch, words=words))
        assert clip not in said_so_far, f"take {number} is a clip he already said: `say` has no such speed"
        said_so_far.append(clip)
        take.quiet(0.8)
        take.speech(clip)
        take.quiet(1.0)
        save(out / f"takes/take{number}.wav", take.samples)
    marks["replies"] = []
    for turn, sentences in enumerate(REPLIES, 1):
        pieces = []
        for part, sentence in enumerate(sentences, 1):
            name = f"reply-{turn}-{part}.wav"
            pieces.append({"text": sentence, "file": name, "frames": len(say(sentence, out / name, rate=24_000))})
        marks["replies"].append(pieces)
    scratch.unlink()
    (out / "marks.json").write_text(json.dumps(marks, indent=1))
    return marks


if __name__ == "__main__":
    made = build(sys.argv[1])
    print(json.dumps({key: made[key] for key in ("first", "talk", "second", "samples")}))
