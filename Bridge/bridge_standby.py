#!/usr/bin/env python3
"""Standby (the wake phrase) on the Mac's side: the switch that shows it to the phone, and the tuning the phone reads.

    python3 Bridge/bridge_standby.py show
    python3 Bridge/bridge_standby.py set threshold=-0.5 cooldown_s=3
    python3 Bridge/bridge_standby.py clear

The tuning is standby.json in the bridge's state folder. The phone asks for it (GET /m/standby/config) when Standby arms
and when Prometheus is opened while it is armed, so a change needs no new build and no bridge restart. The keys and the
limits are those of docs/voice/STANDBY.md, section 14. Nothing else in the file reaches the phone, which clamps again.
"""
import argparse
import json
import os
from pathlib import Path
import re
import sys
import tempfile

FEATURES = ("standby_v1", "standby_diagnostics_v1", "standby_config_v1")
CONFIG_PATH = "/m/standby/config"
FILE = "standby.json"
LIMITS = {
    "threshold": (-2.0, 0.0), "first_look_s": (0.5, 2.0), "look_every_s": (0.25, 2.0), "stop_after_s": (1, 10),
    "tail_every_s": (1, 10), "cooldown_s": (0.5, 10), "lead_ms": (0, 500), "gate_open": (0.1, 0.95),
    "gate_close": (0.05, 0.9), "beat_every_s": (60, 3600),
}
RECIPES = ("par_mix", "par_mix_hq")  # section 5: the ones the app has
KEYS = (*LIMITS, "recipe")
_NUMBER = re.compile(r"[+-]?(?:\d+\.?\d*|\.\d+)", re.ASCII)


def enabled():
    """The owner's switch. Without it the bridge lists no Standby feature and knows no Standby route."""
    return os.environ.get("HERMES_MOBILE_STANDBY") == "1"


def allowed(key, value):
    if key == "recipe":
        return isinstance(value, str) and value in RECIPES
    if key not in LIMITS or type(value) not in (int, float):
        return False
    low, high = LIMITS[key]
    return low <= value <= high or (key == "tail_every_s" and value == 0)  # 0: no looks after `stop_after_s`


def _saved(path):
    """The file's object, or None when there is no file, or none that can be read as one."""
    try:
        saved = json.loads(Path(path).read_text())
    except (OSError, ValueError, RecursionError):
        return None
    return saved if isinstance(saved, dict) else None


def tuning(path):
    """What the phone gets: the known keys whose values are inside their limits. {} means the app's own defaults."""
    saved = _saved(path) or {}
    return {key: saved[key] for key in KEYS if key in saved and allowed(key, saved[key])}


def save(path, values):
    """All or nothing: a temporary file beside it, then a rename. A phone asking meanwhile gets the old or the new."""
    path = Path(path)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=FILE + ".", dir=path.parent)  # mode 0600
    try:
        with os.fdopen(fd, "w") as f:
            f.write(json.dumps(values, indent=2) + "\n")
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise


def state_file():
    from hm_project import _state_dir  # as bridge_diagnostics.default_path finds it
    return _state_dir() / FILE


def _limits(key):
    if key == "recipe":
        return ", ".join(RECIPES)
    return ("0, or " if key == "tail_every_s" else "") + "%g to %g" % LIMITS[key]


def _pair(text):
    """One `key=value` as (key, value). ValueError carries a plain sentence about what is wrong."""
    key, equals, value = text.partition("=")
    if not equals:
        raise ValueError("Write key=value, for example threshold=-0.5.")
    if key not in KEYS:
        raise ValueError("There is no %s. The keys are %s." % (key or "empty key", ", ".join(KEYS)))
    if key == "recipe":
        if value not in RECIPES:
            raise ValueError("recipe=%s is not one of %s." % (value, _limits(key)))
        return key, value
    if not _NUMBER.fullmatch(value):
        raise ValueError("%s is not a number." % text)
    number = float(value) if "." in value else int(value)
    if not allowed(key, number):
        raise ValueError("%s is outside %s." % (text, _limits(key)))
    return key, number


def render(path):
    values, saved = tuning(path), _saved(path)
    out = [str(path)]
    out += ["  %-13s %-12s (%s)" % (key, values.get(key, "app default"), _limits(key)) for key in KEYS]
    if saved is None and Path(path).exists():
        out.append("The file is not a JSON object, so the phone gets its defaults.")
    left = sorted(set(saved or ()) - set(values))
    if left:
        out.append("Left out, unknown or outside the limits: " + ", ".join(left))
    return "\n".join(out)


def main(argv=None):
    parser = argparse.ArgumentParser(description="Read and change the wake-phrase tuning his phone gets from this Mac.")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("show", help="every key, its value and its limits")
    change = commands.add_parser("set", help="change some keys, keep the others")
    change.add_argument("pairs", nargs="+", metavar="key=value")
    commands.add_parser("clear", help="back to the app's defaults")
    args = parser.parse_args(argv)
    path = state_file()
    if args.command != "show":
        try:
            values = {**tuning(path), **dict(map(_pair, args.pairs))} if args.command == "set" else {}
        except ValueError as exc:
            print("%s Nothing was changed." % exc, file=sys.stderr)
            return 2
        try:
            save(path, values)
        except OSError as exc:
            print("Couldn't write %s: %s. Nothing was changed." % (path, exc), file=sys.stderr)
            return 1
    print(render(path))
    return 0


if __name__ == "__main__":
    sys.exit(main())
