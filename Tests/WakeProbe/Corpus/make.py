#!/usr/bin/env python3
"""Builds the wake-phrase corpus into <work>/corpus and writes manifest.jsonl. Nothing is written into the repo.

    python3 make.py <work dir> <WakeProbe binary> [--seed N] [--only positives]

Everything is a stand-in: synthetic voices, computed noise, a computed room, a low-pass filter for a pocket. The
people in it (see people.py) never say a wake phrase. --seed changes every noise and mix under the synthetic voices, not
the speech."""
import argparse
import json
import subprocess
import zlib
from pathlib import Path

import numpy as np
import people
import sound
from sound import RATE, db
from words import (COMMANDS, HELD_OUT, MUSIC, NEAR, NEAR_VOICES, PHRASES, RATES, RINGTONES, TAKES, TALK, TALKERS, VOICES)

LEAD, TAIL = 3.0, 2.5  # seconds of background before and after the speech
SPEECH_DBFS, FLOOR_DBFS = -26, -65
CONDITIONS = ["clean", "pink20", "pink10", "pink5", "talk10", "talk5", "music10", "music0", "pocket", "far"]


def slug(text):
    return "".join(c if c.isalnum() else "-" for c in text.lower())


def lines():
    """Every sentence the system voices have to say."""
    out = []

    def add(id, text, voice, rate, pitch=1.0, **more):
        out.append(dict(id=id, path=f"speech/{id}.wav", text=text, voice=VOICES[voice], rate=rate, pitch=pitch, more=dict(more, voice=voice)))

    for p, phrase in enumerate(PHRASES):
        for v, voice in enumerate(VOICES):
            for r, rate in enumerate(RATES):
                name = f"{slug(phrase)}.{voice}.{r}"
                command = COMMANDS[(p * 3 + v + r * 5) % len(COMMANDS)]
                add(f"{name}.alone", phrase, voice, rate, kind="positive", phrase=phrase)
                add(f"{name}.command", f"{phrase} {command}", voice, rate, kind="positive", phrase=phrase, command=command)
            if voice not in HELD_OUT:
                for t, (rate, pitch) in enumerate(TAKES):
                    add(f"{slug(phrase)}.{voice}.take{t}", phrase, voice, rate, pitch, kind="enroll", phrase=phrase)
    for phrase, texts in NEAR.items():
        for text in texts:
            for voice in NEAR_VOICES:
                add(f"near.{slug(text)}.{voice}", text, voice, 0.5, kind="near", phrase=phrase or None)
    for voice in TALKERS:
        for t, text in enumerate(TALK):
            add(f"talk.{voice}.{t}", text, voice, 0.5, kind="talk")
    return out


def speak(work, probe):
    """Has the probe say every line, and adds word times. Kept between runs."""
    done = work / "corpus/spoken.jsonl"
    wanted = lines()
    if done.exists():
        spoken = {line["id"]: line for line in map(json.loads, done.open())}
        if all(spoken.get(w["id"], {}).get("text") == w["text"] and spoken[w["id"]]["rate"] == w["rate"] for w in wanted):
            return [dict(spoken[w["id"]], more=w["more"]) for w in wanted]
    asked = work / "corpus/lines.jsonl"
    asked.parent.mkdir(parents=True, exist_ok=True)
    asked.write_text("".join(json.dumps({k: v for k, v in w.items() if k != "more"}) + "\n" for w in wanted))
    subprocess.run([probe, "speak", "--in", asked, "--root", work / "corpus", "--out", done], check=True)
    spoken = {line["id"]: line for line in map(json.loads, done.open())}
    return [dict(spoken[w["id"]], more=w["more"]) for w in wanted]


def music(work, random):
    """The macOS ringtones as 16 kHz mono, or made-up music when they are missing."""
    folder = work / "corpus/tones"
    if not folder.exists():
        folder.mkdir(parents=True)
        for tone in sorted(Path(RINGTONES).rglob("*.m4r")):
            subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", tone, folder / f"{tone.stem}.wav"], check=True)
    tones = {path.stem: sound.read(path) for path in sorted(folder.glob("*.wav"))}
    if not all(name in tones for name in MUSIC):
        print("ringtones missing: using made-up music")
        return {"made-up": sound.made_up_music(120, random)}
    return tones


def mix(speech, condition, random, tones, talk, voice):
    """The speech with its background, LEAD seconds in. `speech` is already at SPEECH_DBFS."""
    lead, count = int(LEAD * RATE), len(speech) + int((LEAD + TAIL) * RATE)
    clean = np.zeros(count, dtype=np.float32)
    clean[lead : lead + len(speech)] = speech
    floor = sound.pink(count, random) * db(FLOOR_DBFS)
    if condition == "clean":
        return clean + floor
    if condition.startswith("pink"):
        return clean + floor + sound.pink(count, random) * db(SPEECH_DBFS - int(condition[4:]))
    if condition.startswith("talk"):
        name = random.choice([n for n in talk if n.split(".")[0] != voice])
        other = sound.looped(talk[name], random.integers(len(talk[name])), count)
        return clean + floor + sound.to_level(other, SPEECH_DBFS - int(condition[4:]))
    if condition.startswith("music"):
        tone = tones[random.choice([n for n in tones if n in MUSIC or n == "made-up"])]
        under = sound.looped(tone, random.integers(len(tone)), count)
        return clean + floor + under * (db(SPEECH_DBFS - int(condition[5:])) / sound.rms(under[lead : lead + len(speech)]))
    if condition == "pocket":
        return sound.low_pass(clean, 1_200) * db(-18) + sound.pink(count, random) * db(-62)
    return sound.room(clean, random) * db(-15) + sound.pink(count, random) * db(-62)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("work", type=Path)
    parser.add_argument("probe")
    parser.add_argument("--seed", type=int, default=0)
    parser.add_argument("--only", choices=["positives"])
    options = parser.parse_args()
    work, seed = options.work, options.seed
    out = work / ("corpus" if seed == 0 else f"corpus-seed{seed}")
    spoken = speak(work, options.probe)
    tones = music(work, np.random.default_rng(1))
    talk = {}
    for line in spoken:
        if line["more"]["kind"] == "talk":
            samples = sound.read(work / "corpus" / line["path"])
            talk[line["id"][5:]] = samples[slice(*sound.trim(samples))]
    manifest = []
    for line in spoken:
        more = line["more"]
        if more["kind"] == "talk" or (options.only and more["kind"] != "positive"):
            continue
        samples = sound.read(work / "corpus" / line["path"])
        first, last = sound.trim(samples)
        speech = sound.to_level(samples[first:last], SPEECH_DBFS)
        start = int(LEAD * 1000)
        end = start + len(speech) // 16
        # The phrase ends where the next word starts; alone, where the sound stops.
        count = len((more.get("phrase") or "").split())
        phrase_end = start + line["wordMs"][count] - first // 16 if more.get("command") else end
        for condition in CONDITIONS if more["kind"] == "positive" else ["clean"]:
            id = f"{line['id']}.{condition}"
            random = np.random.default_rng([seed, zlib.crc32(id.encode())])
            sound.write(out / f"clips/{id}.wav", mix(speech, condition, random, tones, talk, more["voice"]))
            manifest.append(dict(more, id=id, path=f"clips/{id}.wav", rate=RATES.index(line["rate"]) if line["rate"] in RATES else None,
                                 condition=condition, text=line["text"], startMs=start, phraseEndMs=phrase_end, endMs=end))
    if not options.only:
        sentences = people.libri(work, manifest, FLOOR_DBFS)
        readers = people.talkers(work, manifest)
        among = lambda speech, condition, random, voice: mix(speech, condition, random, tones, readers, voice)
        people.openings(work, sentences, manifest, among, CONDITIONS, SPEECH_DBFS, FLOOR_DBFS)
        people.names(work, manifest, among, CONDITIONS, SPEECH_DBFS)
        people.voices(work, manifest, among, SPEECH_DBFS)
        random = np.random.default_rng(2)
        joined = np.concatenate(list(tones.values()))
        for kind, samples in {
            "music": joined * db(-26) / sound.rms(joined),
            "noise": np.concatenate([sound.pink(300 * RATE, random) * db(level) for level in (-46, -36, -26)]),
            "silence": sound.pink(900 * RATE, random) * db(FLOOR_DBFS),
        }.items():
            sound.write(out / f"{kind}.wav", samples)
            manifest.append(dict(id=kind, path=f"{kind}.wav", kind=kind))
    (out / "manifest.jsonl").write_text("".join(json.dumps(m) + "\n" for m in manifest))
    print(f"{len(manifest)} clips in {out}")


if __name__ == "__main__":
    main()
