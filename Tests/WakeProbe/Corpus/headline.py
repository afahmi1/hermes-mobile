#!/usr/bin/env python3
"""The headline tables, from a live run of the recommended detector (WakeProbe detect).

    python3 headline.py <work dir> [logs folder, default results/detect]"""
import sys
from collections import Counter, defaultdict
from pathlib import Path

from tally import CONDITIONS, HELD_OUT, PEOPLE_LIKE, Corpus, lines, middle, table, wilson, word_errors

work = Path(sys.argv[1])
folder = work / (sys.argv[2] if len(sys.argv) > 2 else "results/detect")
corpus = Corpus(work)
logs = {log["id"]: log for log in lines(folder / "*.jsonl")}


def tally(chosen):
    """Hits, clips, delays and wakes in the wrong place."""
    hits, count, delays, wrong = 0, 0, [], 0
    for id, clip in corpus.clips.items():
        if id not in logs or not chosen(clip):
            continue
        count += 1
        good = [wake for wake in logs[id]["wakes"] if corpus.is_hit(clip, wake)]
        wrong += len(logs[id]["wakes"]) - len(good)
        if good:
            hits += 1
            if clip.get("phraseEndMs"):
                delays.append(good[0]["ms"] - clip["phraseEndMs"])
    return hits, count, delays, wrong


def cell(chosen):
    hits, count, _, _ = tally(chosen)
    return f"{hits}/{count}" if count else "-"


def rows(groups):
    return [[name] + [cell(lambda c, k=k: chosen(c) and c.get("condition") == k) for k in CONDITIONS] for name, chosen in groups]


print("### Hits, people\n")
table(["phrase"] + CONDITIONS, rows([
    ("sentence openings, 26 readers", lambda c: c["kind"] == "real"),
    *[(f"{p}, isolated", lambda c, p=p: c["kind"] == "name" and c["phrase"] == p) for p in ("happy marvin", "sheila marvin")]]))

phrases = sorted({c["phrase"] for c in corpus.clips.values() if c["kind"] == "positive"})
synthetic = lambda c: c["kind"] == "positive"
print("### Hits, `say` voices (own enrollment, except the three held out)\n")
table(["phrase"] + CONDITIONS, rows(
    [(p, lambda c, p=p: synthetic(c) and c["phrase"] == p) for p in phrases]
    + [("enrolled, voices made from recordings", lambda c: synthetic(c) and c["voice"] in PEOPLE_LIKE and c["voice"] not in HELD_OUT),
       ("enrolled, robotic voices", lambda c: synthetic(c) and c["voice"] not in PEOPLE_LIKE and c["voice"] not in HELD_OUT),
       ("never enrolled: Tessa, Rishi, Flo", lambda c: synthetic(c) and c["voice"] in HELD_OUT)]))

print("### Summary and delay from the end of the phrase to the wake (audio time)\n")
summary = []
for name, chosen in [("openings, clean", lambda c: c["kind"] == "real" and c["condition"] == "clean"),
                     ("openings, other conditions", lambda c: c["kind"] == "real" and c["condition"] != "clean"),
                     ("names, clean", lambda c: c["kind"] == "name" and c["condition"] == "clean"),
                     ("names, other conditions", lambda c: c["kind"] == "name" and c["condition"] != "clean"),
                     ("`say` voices, clean", lambda c: synthetic(c) and c["condition"] == "clean"),
                     ("`say` voices, other conditions", lambda c: synthetic(c) and c["condition"] != "clean")]:
    hits, count, delays, wrong = tally(chosen)
    low, high = wilson(hits, count)
    delay = f"{middle(delays) / 1000:.2f} / {middle(delays, 0.9) / 1000:.2f}" if delays else "-"
    summary.append([name, f"{hits}/{count}", f"{100 * hits / max(1, count):.1f} ({low}-{high})", delay, wrong])
table(["clips", "hits", "% (95% interval)", "delay s, median / 90%", "wakes elsewhere in the clip"], summary)

print("### False accepts\n")
kinds = defaultdict(lambda: [0.0, Counter(), Counter(), 0])
armed = 0
for id, log in logs.items():
    kind = corpus.clips[id]["kind"]
    if kind not in ("speech", "music", "noise", "silence"):
        continue
    entry = kinds[kind]
    entry[0] += log["ms"] / 3.6e6
    entry[3] += log["looks"]
    for wake in log["wakes"]:
        name = wake["phrase"].split()[-1] if kind == "speech" else ""
        real_name = name and corpus.said(id, name, wake["startMs"], wake["endMs"])
        entry[2 if real_name else 1][(wake["phrase"], wake.get("enrolled") or "as typed")] += 1
enrolled = len({c["voice"] for c in corpus.clips.values() if c["kind"] == "enroll"})
rows_ = []
for kind in ("speech", "music", "noise", "silence"):
    hours, wrong, named, looks = kinds[kind]
    for label, is_typed, sets in (("as typed", True, 1), ("with enrollment", False, enrolled)):
        count = sum(n for (_, who), n in wrong.items() if (who == "as typed") == is_typed)
        name = sum(n for (_, who), n in named.items() if (who == "as typed") == is_typed)
        exposure = hours * len(phrases) * sets
        rows_.append([kind, f"{hours:.2f}", label, f"{exposure:.1f}", count, f"{count / exposure:.3f}" if exposure else "-", name or "-", f"{looks / hours:.0f}" if hours else "-"])
table(["audio", "hours", "phrases", "phrase-hours", "false accepts", "per phrase-hour", "the name really said, without the greeting", "looks per hour"], rows_)
for kind in kinds:
    for (phrase, who), count in kinds[kind][1].most_common(12):
        print(f"- {kind}: \"{phrase}\" ({who}) x{count}")

print("\n### Near misses (4 voices each) that woke it\n")
near = defaultdict(lambda: [0, 0, 0])
for id, log in logs.items():
    clip = corpus.clips[id]
    if clip["kind"] == "near":
        entry = near[clip["text"]]
        entry[0] += 1
        entry[1] += any(not wake.get("enrolled") for wake in log["wakes"])
        entry[2] += len({(wake["phrase"], wake["enrolled"]) for wake in log["wakes"] if wake.get("enrolled")})
table(["said", "clips", "woke a phrase as typed", f"wakes of the {enrolled * len(phrases)} enrolled phrases"],
      [[text, *counts] for text, counts in sorted(near.items(), key=lambda item: -item[1][1] * 100 - item[1][2]) if counts[1] or counts[2]])
print(f"{sum(1 for counts in near.values() if not counts[1] and not counts[2])} of {len(near)} near-miss texts woke nothing.\n")

print("### Same breath: the command after the phrase\n")
spoken = []
for name, chosen in [("voices made from recordings, clean", lambda c: c["voice"] in PEOPLE_LIKE and c["condition"] == "clean"),
                     ("voices made from recordings, all conditions", lambda c: c["voice"] in PEOPLE_LIKE)]:
    errors, words, control, exact, count = 0, 0, 0, 0, 0
    for id, clip in corpus.clips.items():
        if id not in logs or not clip.get("command") or not chosen(clip):
            continue
        good = [wake for wake in logs[id]["wakes"] if corpus.is_hit(clip, wake) and wake.get("rest") is not None]
        if not good:
            continue
        wrong, length = word_errors(clip["command"], good[0]["rest"])
        errors, words, count, exact = errors + wrong, words + length, count + 1, exact + (wrong == 0)
        control += word_errors(clip["command"], logs[id].get("control") or "")[0]
    if count:
        spoken.append([name, count, f"{100 * errors / words:.1f}%", f"{exact}/{count}", f"{100 * control / words:.1f}%"])
table(["clips that woke", "n", "word errors after the wake", "every word right", "word errors from the true end of the phrase"], spoken)
