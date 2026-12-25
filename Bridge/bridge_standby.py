#!/usr/bin/env python3
"""Standby (the wake phrase) on the Mac's side: the switch that shows it to the phone, and the tuning the phone reads.

    python3 Bridge/bridge_standby.py on
    python3 Bridge/bridge_standby.py off
    python3 Bridge/bridge_standby.py show
    python3 Bridge/bridge_standby.py set threshold=-0.5 cooldown_s=3
    python3 Bridge/bridge_standby.py clear

The switch is standby.on in the bridge's state folder: `on` writes that file, `off` removes it. The bridge looks for it
at every request, so neither needs a restart. HERMES_MOBILE_STANDBY=1 in the service's environment does the same.

The tuning is standby.json in the same folder. The phone asks for it (GET /m/standby/config) when Standby arms and when
Prometheus is opened while it is armed, so a change needs no new build and no bridge restart. Its keys and limits are
those of docs/voice/STANDBY.md, sections 5, 14 and 15. Nothing else in it reaches the phone, which clamps again.

The three resume_* keys say how the phone gets the microphone back after an interruption (docs/voice/bridge.md, Tuning).
"""
import argparse
import json
import os
from pathlib import Path
import re
import sys
import tempfile

FEATURES = ("standby_v1", "standby_diagnostics_v1", "standby_config_v1", "standby_diagnostics_v2")
CONFIG_PATH = "/m/standby/config"
SETTING = "HERMES_MOBILE_STANDBY"
FLAG = "standby.on"  # only its being there counts, not what is in it
FILE = "standby.json"
LIMITS = {
    "threshold": (-2.0, 0.0), "first_look_s": (0.5, 2.0), "look_every_s": (0.25, 2.0), "stop_after_s": (1, 10),
    "tail_every_s": (1, 10), "cooldown_s": (0.5, 10), "lead_ms": (0, 500), "gate_open": (0.1, 0.95),
    "gate_close": (0.05, 0.9), "beat_every_s": (60, 3600), "resume_starts": (1, 6),
}
WHOLE = ("resume_starts",)  # counted, so 2.5 of them is no value
RECIPES = ("par_mix",)  # section 5: the ones the app has
WORDS = {"recipe": RECIPES, "resume_order": ("activate_first", "engine_first"),
         "resume_deactivate": ("never", "after_failed_start")}
GATE = {"gate_open": 0.5, "gate_close": 0.35}  # the app's own, for the one that is not set
KEYS = (*LIMITS, *WORDS)
_NUMBER = re.compile(r"[+-]?(?:\d+\.?\d*|\.\d+)", re.ASCII)


def switches(state, environ=os.environ):
    """(flag, setting): the two ways the owner's switch can be on. One of them is enough."""
    return (Path(state) / FLAG).is_file(), environ.get(SETTING) == "1"


def enabled(state):
    """The owner's switch. Without it the bridge lists no Standby feature and knows no Standby route."""
    return any(switches(state))


def allowed(key, value):
    if key in WORDS:
        return isinstance(value, str) and value in WORDS[key]
    if key not in LIMITS or type(value) not in ((int,) if key in WHOLE else (int, float)):
        return False
    low, high = LIMITS[key]
    return low <= value <= high or (key == "tail_every_s" and value == 0)  # 0: no looks after `stop_after_s`


def _gate_problem(values):
    """Section 15: the gate closes below the level it opens at. A sentence about values that say otherwise, or None."""
    level = {**GATE, **values}
    if level["gate_close"] < level["gate_open"]:
        return None
    close, opens = ("%s (%s%s)" % (key, level[key], "" if key in values else ", the app's own")
                    for key in ("gate_close", "gate_open"))
    return "%s must be below %s." % (close, opens)


def _checked(saved):
    """(values, gate problem): the known keys whose values are inside their limits, without a gate that cannot work."""
    values = {key: saved[key] for key in KEYS if key in saved and allowed(key, saved[key])}
    problem = _gate_problem(values)
    return {key: value for key, value in values.items() if not problem or key not in GATE}, problem


def _saved(path):
    """The file's object, or None when there is no file, or none that can be read as one."""
    try:
        saved = json.loads(Path(path).read_text())
    except (OSError, ValueError, RecursionError):
        return None
    return saved if isinstance(saved, dict) else None


def tuning(path):
    """What the phone gets of the file. {} means the app's own defaults."""
    return _checked(_saved(path) or {})[0]


def _write(path, text):
    """All or nothing: a temporary file beside it, then a rename. A phone asking meanwhile gets the old or the new."""
    path = Path(path)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=path.name + ".", dir=path.parent)  # mode 0600
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise


def save(path, values):
    _write(path, json.dumps(values, indent=2) + "\n")


def state_file():
    from hm_project import _state_dir  # as bridge_diagnostics.default_path finds it
    return _state_dir() / FILE


def _limits(key):
    if key in WORDS:
        return ", ".join(WORDS[key])
    return ("0, or " if key == "tail_every_s" else "") + "%g to %g" % LIMITS[key]


def _pair(text):
    """One `key=value` as (key, value). ValueError carries a plain sentence about what is wrong."""
    key, equals, value = text.partition("=")
    if not equals:
        raise ValueError("Write key=value, for example threshold=-0.5.")
    if key not in KEYS:
        raise ValueError("There is no %s. The keys are %s." % (key or "empty key", ", ".join(KEYS)))
    if key in WORDS:
        if value not in WORDS[key]:
            what = "a recipe" if key == "recipe" else "one"
            raise ValueError("%s is not %s the app has (%s)." % (text, what, _limits(key)))
        return key, value
    if not _NUMBER.fullmatch(value):
        raise ValueError("%s is not a number." % text)
    number = float(value) if "." in value else int(value)
    if key in WHOLE and type(number) is not int:
        raise ValueError("%s is not a whole number." % text)
    if not allowed(key, number):
        raise ValueError("%s is outside %s." % (text, _limits(key)))
    return key, number


def _bridge_environ(state):
    """The bridge's environment: the installed service's when this is its folder, else this command's own."""
    from hm_project import _service_env, _state_dir
    service = _service_env()
    return service if service and _state_dir({}, service) == state else os.environ


def render_switch(state):
    flag, setting = switches(state, _bridge_environ(state))
    why = ["the flag %s" % (state / FLAG)] if flag else []
    if setting:
        why.append("%s=1 in the bridge's environment (%s= Bridge/install.sh removes it)" % (SETTING, SETTING))
    return "Standby is on: %s." % " and ".join(why) if why else "Standby is off."


def render(path):
    saved = _saved(path)
    values, problem = _checked(saved or {})
    out = [str(path)]
    out += ["  %-17s %-14s (%s)" % (key, values.get(key, "app default"), _limits(key)) for key in KEYS]
    if saved is None and Path(path).exists():
        out.append("The file is not a JSON object, so the phone gets its defaults.")
    left = sorted(set(saved or ()) - set(values))
    if left:
        out.append("Left out, unknown or outside the limits: " + ", ".join(left))
    if problem:
        out.append(problem)
    return "\n".join(out)


def main(argv=None):
    parser = argparse.ArgumentParser(description="The wake phrase on his phone: its switch and its tuning on this Mac.")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("on", help="show the wake phrase to his phone, without a restart")
    commands.add_parser("off", help="hide it again")
    commands.add_parser("show", help="the switch, then every key, its value and its limits")
    change = commands.add_parser("set", help="change some keys, keep the others")
    change.add_argument("pairs", nargs="+", metavar="key=value")
    commands.add_parser("clear", help="back to the app's defaults")
    args = parser.parse_args(argv)
    path = state_file()
    switching = args.command in ("on", "off")
    target = path.with_name(FLAG) if switching else path
    try:
        if args.command == "on":
            _write(target, "The wake phrase is on while this file is here. Bridge/bridge_standby.py off removes it.\n")
        elif args.command == "off":
            target.unlink(missing_ok=True)
        elif args.command == "set":
            values = {**tuning(target), **dict(map(_pair, args.pairs))}
            if problem := _gate_problem(values):
                raise ValueError(problem)
            save(target, values)
        elif args.command == "clear":
            save(target, {})
    except ValueError as exc:
        print("%s Nothing was changed." % exc, file=sys.stderr)
        return 2
    except OSError as exc:
        verb = "remove" if args.command == "off" else "write"
        print("Couldn't %s %s: %s. Nothing was changed." % (verb, target, exc), file=sys.stderr)
        return 1
    print(render_switch(path.parent))
    if not switching:
        print(render(path))
    return 0


if __name__ == "__main__":
    sys.exit(main())
