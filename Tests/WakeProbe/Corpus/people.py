"""The parts of the corpus with people in them. No recording has anyone saying a wake phrase, so two stand-ins: the
opening words of read sentences (LibriSpeech dev-clean-2), and two single words by the same person joined into a
made-up name (Speech Commands, recorded by volunteers on their own phones and laptops)."""
import json
import subprocess
import zlib

import numpy as np
import sound
from sound import RATE, db

NAMES = [("happy", "marvin"), ("sheila", "marvin")]
SPEAKERS, SPEAKERS_PER_CONDITION = 300, 50


def libri(work, manifest, floor):
    """LibriSpeech dev-clean-2: each chapter as one stream, sentences a second apart so each one is a fresh start."""
    sentences = []
    for chapter in sorted((work / "downloads/LibriSpeech/dev-clean-2").glob("*/*")):
        name = f"speech/libri-{chapter.parent.name}-{chapter.name}"
        random = np.random.default_rng(zlib.crc32(name.encode()))
        words = dict(line.split(" ", 1) for line in next(chapter.glob("*.trans.txt")).read_text().splitlines())
        parts, at = [np.zeros(RATE, dtype=np.float32)], RATE
        for flac in sorted(chapter.glob("*.flac")):
            temporary = work / "tmp/flac.wav"
            temporary.parent.mkdir(exist_ok=True)
            subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", flac, temporary], check=True)
            samples = sound.read(temporary)
            sentences.append(dict(stream=name, id=flac.stem, startMs=at // 16, endMs=(at + len(samples)) // 16, text=words[flac.stem].lower()))
            parts += [samples, np.zeros(RATE, dtype=np.float32)]
            at += len(samples) + RATE
        whole = np.concatenate(parts)
        sound.write(work / f"corpus/{name}.wav", whole + sound.pink(len(whole), random) * db(floor))
        manifest.append(dict(id=name, path=f"{name}.wav", kind="speech", voice=chapter.parent.name))
    (work / "corpus/sentences.jsonl").write_text("".join(json.dumps(s) + "\n" for s in sentences))
    return sentences


def talkers(work, manifest):
    """Other readers, for a competing voice that is a person."""
    streams = [(m["id"], m["voice"]) for m in manifest if m["kind"] == "speech"]
    return {f"{voice}.{name}": sound.read(work / f"corpus/{name}.wav") for name, voice in streams[::5]}


def openings(work, sentences, manifest, mix, conditions, level, floor):
    """The start of every sentence, with its own first words (ten letters or more) as the phrase someone typed. Read
    speech, in one breath with what follows, and common words. Every fifth sentence also goes through the other
    conditions."""
    for index, sentence in enumerate(sentences):
        random = np.random.default_rng(zlib.crc32(sentence["id"].encode()))
        whole = sound.read(work / f"corpus/{sentence['stream']}.wav")
        start, end = sentence["startMs"] * 16, min(sentence["endMs"], sentence["startMs"] + 4_000) * 16
        speech = whole[start:end]
        samples = np.concatenate([np.zeros(RATE * 3 // 2), speech, np.zeros(RATE)]) + sound.pink(len(speech) + RATE * 5 // 2, random) * db(floor)
        words, phrase = sentence["text"].split(), []
        while words and (len(phrase) < 2 or sum(len(w.replace("'", "")) for w in phrase) < 10):
            phrase.append(words.pop(0))
        id = f"real.{sentence['id']}"
        sound.write(work / f"corpus/clips/{id}.wav", samples)
        entry = dict(kind="real", voice=sentence["id"].split("-")[0], phrase=" ".join(phrase), text=sentence["text"])
        manifest.append(dict(entry, id=id, path=f"clips/{id}.wav", condition="clean", startMs=1_500, endMs=1_500 + len(speech) // 16))
        for condition in conditions[1:] if index % 5 == 0 else []:
            id = f"real.{sentence['id']}.{condition}"
            random = np.random.default_rng([0, zlib.crc32(id.encode())])
            sound.write(work / f"corpus/clips/{id}.wav", mix(sound.to_level(speech, level), condition, random, entry["voice"]))
            manifest.append(dict(entry, id=id, path=f"clips/{id}.wav", condition=condition, startMs=3_000, endMs=3_000 + len(speech) // 16))


def joined(folder, files, level):
    words = [sound.read(folder / file) for file in files]
    words = [sound.to_level(word[slice(*sound.word_bounds(word))], level) for word in words]
    return np.concatenate([words[0], np.zeros(RATE * 80 // 1_000, dtype=np.float32), words[1]])


def voices(work, manifest, mix, level):
    """The same phrase twice by the same person, from different recordings, for the speaker check."""
    folder = work / "downloads/speech_commands"
    for first, second in NAMES:
        takes = [{}, {}]
        for take, word in enumerate((first, second)):
            for path in sorted((folder / word).glob("*.wav")):
                takes[take].setdefault(path.name.split("_")[0], []).append(f"{word}/{path.name}")
        for speaker in sorted(set(takes[0]) & set(takes[1])):
            if min(len(takes[0][speaker]), len(takes[1][speaker])) < 2:
                continue
            for take in (0, 1):
                speech = joined(folder, (takes[0][speaker][take], takes[1][speaker][take]), level)
                for condition in ("clean",) if take == 0 else ("clean", "pink10", "far"):
                    id = f"voice.{first}-{second}.{speaker}.{take}.{condition}"
                    random = np.random.default_rng([0, zlib.crc32(id.encode())])
                    sound.write(work / f"corpus/clips/{id}.wav", mix(speech, condition, random, speaker))
                    manifest.append(dict(kind="voice", voice=speaker, phrase=f"{first} {second}", id=id, path=f"clips/{id}.wav", condition=condition,
                                         rate=take, startMs=3_000, phraseEndMs=3_000 + len(speech) // 16, endMs=3_000 + len(speech) // 16))


def names(work, manifest, mix, conditions, level):
    """Two words by the same person, 80 ms apart: an isolated, name-like phrase on many people's own microphones."""
    folder = work / "downloads/speech_commands"
    for number, (first, second) in enumerate(NAMES):
        speakers = [{path.name.split("_")[0]: f"{word}/{path.name}" for path in sorted((folder / word).glob("*.wav"), reverse=True)} for word in (first, second)]
        both = sorted(set(speakers[0]) & set(speakers[1]))[number :: len(NAMES)][:SPEAKERS]
        for index, speaker in enumerate(both):
            speech = joined(folder, [files[speaker] for files in speakers], level)
            for condition in conditions if index < SPEAKERS_PER_CONDITION else conditions[:1]:
                id = f"name.{first}-{second}.{speaker}.{condition}"
                random = np.random.default_rng([0, zlib.crc32(id.encode())])
                sound.write(work / f"corpus/clips/{id}.wav", mix(speech, condition, random, speaker))
                end = 3_000 + len(speech) // 16
                manifest.append(dict(kind="name", voice=speaker, phrase=f"{first} {second}", text=f"{first} {second}", id=id, path=f"clips/{id}.wav",
                                     condition=condition, startMs=3_000, phraseEndMs=end, endMs=end))
