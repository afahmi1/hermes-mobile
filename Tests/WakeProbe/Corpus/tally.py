"""Counting shared by the tables: what is a hit, what is a false accept, how sure is a rate."""
import json
import re
from collections import defaultdict
from pathlib import Path

CONDITIONS = ["clean", "pink20", "pink10", "pink5", "talk10", "talk5", "music10", "music0", "pocket", "far"]
PEOPLE_LIKE = ["Samantha", "Daniel", "Moira", "Karen", "Tessa", "Rishi"]  # the voices made from recordings
HELD_OUT = ["Tessa", "Rishi", "Flo"]


def lines(pattern):
    """All JSON lines of the files that match, for example results/detect/*.jsonl."""
    pattern = Path(pattern)
    return [json.loads(line) for path in sorted(pattern.parent.glob(pattern.name)) for line in path.open()]


def plain(text):
    return re.sub(r"[^a-z0-9 ]", "", text.lower().replace("'", ""))


class Corpus:
    def __init__(self, work):
        self.clips = {clip["id"]: clip for clip in lines(work / "corpus/manifest.jsonl")}
        self.sentences = defaultdict(list)
        for sentence in lines(work / "corpus/sentences.jsonl"):
            self.sentences[sentence["stream"]].append(sentence)

    def said(self, stream, phrase, start, end):
        """Are these words in what was being read around that time?"""
        near = " ".join(plain(s["text"]) for s in self.sentences[stream] if s["startMs"] - 1500 <= end and s["endMs"] + 1500 >= start)
        return plain(phrase).replace(" ", "") in near.replace(" ", "")

    def is_hit(self, clip, wake):
        """The phrase, and not something else in the clip: found where it is, or, for a detector that does not say
        where, heard after it began."""
        if wake.get("startMs") is not None:
            return -600 <= wake["startMs"] - clip["startMs"] <= 900
        return wake["ms"] >= clip["startMs"] + 200


def fire(events, threshold, cooldown=2000):
    """The events that would wake the app at this threshold."""
    out, until = [], -1
    for event in events:
        if event["score"] >= threshold and event["ms"] >= until:
            out.append(event)
            until = event["ms"] + cooldown
    return out


def wilson(hits, count):
    """95 percent interval for a rate, in percent."""
    if not count:
        return (0, 100)
    z, p = 1.96, hits / count
    middle, spread = p + z * z / 2 / count, z * ((p * (1 - p) + z * z / 4 / count) / count) ** 0.5
    return tuple(round(100 * (middle + sign * spread) / (1 + z * z / count)) for sign in (-1, 1))


def word_errors(said, heard):
    """Edit distance in words."""
    a, b = plain(said).split(), plain(heard).split()
    row = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        new = [i]
        for j, y in enumerate(b, 1):
            new.append(min(row[j - 1] + (x != y), row[j] + 1, new[j - 1] + 1))
        row = new
    return row[-1], len(a)


def middle(values, share=0.5):
    values = sorted(values)
    return values[min(len(values) - 1, int(share * len(values)))] if values else None


def table(header, rows):
    print("| " + " | ".join(header) + " |")
    print("|" + "---|" * len(header))
    for row in rows:
        print("| " + " | ".join(str(cell) for cell in row) + " |")
    print()
