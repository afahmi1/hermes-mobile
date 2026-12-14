"""Check the local product listings without contacting App Store Connect."""
from pathlib import Path
import json
import re
import sys

ROOT = Path(__file__).resolve().parents[1] / "metadata"
LIMITS = {"name": 30, "subtitle": 30, "promotionalText": 170, "keywords": 100, "description": 4000}
TRADEMARKS = re.compile(
    r"\b(apple|iphone|ipad|mac|macos|ios|ipados|watchos|siri|icloud|imac|macbook|airpods|ipod|tvOS)\b",
    re.IGNORECASE,
)


def check(data):
    for field, limit in LIMITS.items():
        value = data.get(field)
        if not isinstance(value, str) or not value.strip() or len(value) > limit:
            yield f"{field} must contain 1 to {limit} characters"
    if any(not isinstance(data.get(field), str) for field in LIMITS):
        return
    terms = data["keywords"].casefold().split(",")
    if any(not term or re.search(r"\s", term) for term in terms):
        yield "Empty keyword or whitespace in keyword list"
    if len(set(terms)) != len(terms):
        yield "Duplicate keyword"
    title = (data["name"] + " " + data["subtitle"]).casefold()
    for term in terms:
        if term and re.search(rf"(?<!\w){re.escape(term)}(?!\w)", title):
            yield f"Keyword already in name or subtitle: {term}"
    for field in ("keywords", "subtitle"):
        if TRADEMARKS.search(data[field]):
            yield f"Apple trademark in {field}"
    for field in LIMITS:
        if re.search(r"\u2014|#1|\bfree\b", data[field], re.IGNORECASE):
            yield f"Review punctuation or promotional claims in {field}"


if __name__ == "__main__":
    paths = [ROOT / "en-US.json", *sorted((ROOT / "locales").glob("*.json"))]
    errors = [f"{path.stem}: {message}" for path in paths for message in check(json.loads(path.read_text()))]
    if len(paths) != 50:
        errors.append(f"Expected 50 product listings, found {len(paths)}")
    if errors:
        sys.exit("\n".join(errors))
    print(f"Checked {len(paths)} local listings.")
