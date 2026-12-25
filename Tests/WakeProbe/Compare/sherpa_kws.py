#!/usr/bin/env python3
"""Comparison only: sherpa-onnx keyword spotting (zipformer, 3.3 M parameters) over the same corpus.

    python3 sherpa_kws.py <work dir> <out.jsonl> --threshold 0.25 [--score 1.0] [--kinds a,b] [--shard 0/4]
    python3 sherpa_kws.py <work dir> <out.jsonl> --cost        # processor time per second of audio

Needs a Python with sherpa_onnx, sentencepiece and numpy. Audio goes in 100 ms at a time, as for the other candidates;
there is no voice gate in front. The trigger threshold is part of the search, so each one is a run of its own."""
import argparse
import json
import resource
import time
import wave
from pathlib import Path

import numpy as np
import sentencepiece
import sherpa_onnx

MODEL = "downloads/sherpa-onnx-kws-zipformer-gigaspeech-3.3M-2024-01-01"
STEP = 1_600


def read(path):
    with wave.open(str(path)) as file:
        return np.frombuffer(file.readframes(file.getnframes()), dtype=np.int16).astype(np.float32) / 32768


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("work", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--threshold", type=float, default=0.25)
    parser.add_argument("--score", type=float, default=1.0)
    parser.add_argument("--kinds", default="positive,near,speech,real,music,noise,silence")
    parser.add_argument("--conditions")
    parser.add_argument("--shard", default="0/1")
    parser.add_argument("--openings", type=int, default=0,
                        help="on speech, arm this many of the sentence openings at once instead of the typed phrases one by one")
    parser.add_argument("--full", action="store_true", help="the full-precision encoder instead of int8")
    parser.add_argument("--cost", action="store_true")
    options = parser.parse_args()
    folder = options.work / MODEL
    kind = "" if options.full else ".int8"
    part = lambda name: str(folder / f"{name}-epoch-12-avg-2-chunk-16-left-64{kind}.onnx")
    pieces = sentencepiece.SentencePieceProcessor(model_file=str(folder / "bpe.model"))
    spell = lambda phrase: " ".join(pieces.encode(phrase.upper(), out_type=str))

    clips = [json.loads(line) for line in (options.work / "corpus/manifest.jsonl").open()]
    typed = sorted({clip["phrase"] for clip in clips if clip["kind"] == "positive"})
    first = options.out.with_suffix(".keywords")
    first.parent.mkdir(parents=True, exist_ok=True)
    first.write_text(spell(typed[0]) + "\n")
    # One decoder path set per phrase, so phrases do not push each other out of the search.
    spotter = sherpa_onnx.KeywordSpotter(
        tokens=str(folder / "tokens.txt"), encoder=part("encoder"), decoder=part("decoder"), joiner=part("joiner"),
        num_threads=1, keywords_file=str(first), keywords_score=options.score, keywords_threshold=options.threshold, provider="cpu")

    openings = sorted({clip["phrase"] for clip in clips if clip["kind"] == "real"})
    openings = openings[:: max(1, len(openings) // options.openings)][: options.openings] if options.openings else []
    spelled = {spell(phrase).replace(" ", ""): phrase for phrase in openings}

    def run(samples, phrase):
        stream, events = spotter.create_stream(spell(phrase)), []
        for at in range(0, len(samples), STEP):
            stream.accept_waveform(16_000, samples[at : at + STEP])
            while spotter.is_ready(stream):
                spotter.decode_stream(stream)
                if spotter.get_result(stream):
                    events.append(dict(ms=min(at + STEP, len(samples)) // 16, score=1, utterance=0))
                    spotter.reset_stream(stream)
        return events

    def run_openings(samples):
        """Which of many phrases fired, and when."""
        stream, events = spotter.create_stream("/".join(spell(phrase) for phrase in openings)), []
        for at in range(0, len(samples), STEP):
            stream.accept_waveform(16_000, samples[at : at + STEP])
            while spotter.is_ready(stream):
                spotter.decode_stream(stream)
                found = spotter.get_result(stream)
                if found:
                    events.append((spelled.get(found.replace(" ", ""), found), dict(ms=min(at + STEP, len(samples)) // 16, score=1, utterance=0)))
                    spotter.reset_stream(stream)
        return events

    if options.cost:
        for name in ("silence", "noise", "music", "speech"):
            clip = next(clip for clip in clips if clip["kind"] == name)
            samples = read(options.work / "corpus" / clip["path"])[: 300 * 16_000]
            usage, start = resource.getrusage(resource.RUSAGE_SELF), time.perf_counter()
            run(samples, typed[0])
            after = resource.getrusage(resource.RUSAGE_SELF)
            seconds = len(samples) / 16_000
            print(f"{name}: {seconds:.0f} s, elapsed {(time.perf_counter() - start) / seconds:.4f}, cpu "
                  f"{(after.ru_utime + after.ru_stime - usage.ru_utime - usage.ru_stime) / seconds:.4f} per second of audio")
        print(f"peak memory {resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1e6:.0f} MB")
        return
    index, count = map(int, options.shard.split("/"))
    kinds = options.kinds.split(",")
    conditions = options.conditions.split(",") if options.conditions else None
    chosen = [c for c in clips if c["kind"] in kinds and (not conditions or not c.get("condition") or c["condition"] in conditions)]
    with options.out.open("w") as out:
        for clip in sorted(chosen, key=lambda c: (c["kind"], c["id"]))[index::count]:
            samples = read(options.work / "corpus" / clip["path"])
            if openings:
                for phrase, event in run_openings(samples):
                    out.write(json.dumps(dict(id=clip["id"], phrase=phrase, events=[event])) + "\n")
                continue
            for phrase in [clip["phrase"]] if clip["kind"] in ("positive", "real") else typed:
                out.write(json.dumps(dict(id=clip["id"], phrase=phrase, events=run(samples, phrase))) + "\n")


main()
