#!/usr/bin/env python3
"""Collect the HERMES_MOBILE_* settings install.sh writes into the service definition.

Defaults come from the service already installed under the same label (a launchd plist or a systemd user
unit), so re-running the installer never drops a setting. The caller's environment overrides them: a
variable set to a value replaces the old one, a variable set to the empty string removes it.

    install_env.py --plist PATH | --unit PATH      prints NAME NUL VALUE NUL records on stdout
    (names only, never values, go to stderr)

HERMES_MOBILE_LABEL and HERMES_MOBILE_ALLOW_TEMP_STATE are installer-only and never carried.

A HERMES_MOBILE_STATE_DIR in a temporary or scratch folder is never written into the service (and one already
there is dropped): tests export one, and a service that adopted it ran on throwaway state, with a new signing
secret (every phone signed out), empty devices and projects, until the folder was pruned. Set
HERMES_MOBILE_ALLOW_TEMP_STATE=1 to install with one on purpose.
"""
import os
import plistlib
import re
import sys
import tempfile

PREFIX = "HERMES_MOBILE_"
ALLOW_TEMP_STATE = "HERMES_MOBILE_ALLOW_TEMP_STATE"
STATE_DIR = "HERMES_MOBILE_STATE_DIR"
INSTALLER_ONLY = {"HERMES_MOBILE_LABEL", ALLOW_TEMP_STATE}
NAME_RE = re.compile(r"^HERMES_MOBILE_[A-Z0-9_]+$")
_ESC = {"n": "\n", "t": "\t", "\\": "\\", '"': '"', "'": "'", "s": " "}


def carried(name):
    return bool(NAME_RE.match(name)) and name not in INSTALLER_ONLY


def read_plist(path):
    try:
        with open(path, "rb") as f:
            env = (plistlib.load(f) or {}).get("EnvironmentVariables") or {}
    except (OSError, ValueError, plistlib.InvalidFileException):
        return {}
    return {k: v for k, v in env.items() if isinstance(k, str) and isinstance(v, str) and carried(k)}


def _words(text):
    """Split an Environment= value the way systemd does: whitespace-separated, '...' and "..." quoting,
    backslash escapes, %% for a literal percent."""
    out, cur, quote, i, started = [], [], None, 0, False
    while i < len(text):
        c = text[i]
        if c == "\\" and i + 1 < len(text):
            cur.append(_ESC.get(text[i + 1], text[i + 1]))
            i += 2
            started = True
            continue
        if quote:
            if c == quote:
                quote = None
            else:
                cur.append(c)
        elif c in "\"'":
            quote, started = c, True
        elif c.isspace():
            if started:
                out.append("".join(cur))
                cur, started = [], False
        else:
            cur.append(c)
            started = True
        i += 1
    if started:
        out.append("".join(cur))
    return [w.replace("%%", "%") for w in out]


def read_unit(path):
    env = {}
    try:
        with open(path, encoding="utf-8") as f:
            lines = f.read().splitlines()
    except OSError:
        return env
    for line in lines:
        line = line.strip()
        if not line.startswith("Environment="):
            continue
        for word in _words(line[len("Environment="):]):
            name, sep, value = word.partition("=")
            if sep and carried(name):
                env[name] = value
    return env


def merge(existing, environ):
    """Returns (merged, adopted_names, overridden_names, removed_names)."""
    merged = dict(existing)
    overridden, removed = [], []
    for name, value in environ.items():
        if not carried(name):
            continue
        if value == "":
            if name in merged:
                removed.append(name)
            merged.pop(name, None)
        else:
            if name in existing and existing[name] != value:
                overridden.append(name)
            merged[name] = value
    adopted = sorted(n for n in existing if n in merged and n not in environ)
    return merged, adopted, sorted(overridden), sorted(removed)


def transient(path, environ=None):
    """True for a folder that is temporary or scratch: the system temp dirs, TMPDIR, Hermes's cache (where its
    scratch lives), or a test bootstrap's state dir."""
    if not path:
        return False
    environ = os.environ if environ is None else environ
    real = os.path.realpath(os.path.expanduser(path))
    hermes = environ.get("HERMES_HOME") or os.path.join(os.path.expanduser("~"), ".hermes")
    bases = {tempfile.gettempdir(), environ.get("TMPDIR") or "", "/tmp", "/private/tmp", "/var/folders",
             "/private/var/folders", os.path.join(hermes, "cache")}
    for base in bases:
        if base:
            b = os.path.realpath(os.path.expanduser(base)).rstrip("/")
            if b and (real == b or real.startswith(b + "/")):
                return True
    return os.path.basename(real).startswith("hermes-mobile-test-state-")


def guard_state_dir(existing, merged, environ):
    """Keep a temporary HERMES_MOBILE_STATE_DIR out of the service. Returns (merged, note or None)."""
    want = merged.get(STATE_DIR)
    if not want or environ.get(ALLOW_TEMP_STATE) == "1" or not transient(want, environ):
        return merged, None
    merged = dict(merged)
    prior = existing.get(STATE_DIR)
    if environ.get(STATE_DIR) == want and prior and not transient(prior, environ):
        merged[STATE_DIR] = prior
        return merged, ("Ignored HERMES_MOBILE_STATE_DIR from your environment: it is a temporary folder (tests set "
                        "one). The service keeps its own. Set HERMES_MOBILE_ALLOW_TEMP_STATE=1 to use it anyway.")
    merged.pop(STATE_DIR)
    return merged, ("Left HERMES_MOBILE_STATE_DIR out of the service: it is a temporary folder (tests set one), so "
                    "the bridge keeps its state in HERMES_HOME/mobile. Set HERMES_MOBILE_ALLOW_TEMP_STATE=1 to use "
                    "it anyway.")


def main(argv):
    if len(argv) != 3 or argv[1] not in ("--plist", "--unit"):
        sys.stderr.write(__doc__)
        return 2
    existing = read_plist(argv[2]) if argv[1] == "--plist" else read_unit(argv[2])
    merged, adopted, overridden, removed = merge(existing, os.environ)
    merged, note = guard_state_dir(existing, merged, os.environ)
    if note:
        sys.stderr.write(note + "\n")
    if adopted:
        sys.stderr.write("Kept from the existing service: %s\n" % ", ".join(adopted))
    if overridden:
        sys.stderr.write("Replaced by your environment: %s\n" % ", ".join(overridden))
    if removed:
        sys.stderr.write("Removed (set to empty): %s\n" % ", ".join(removed))
    out = sys.stdout.buffer
    for name in sorted(merged):
        out.write(name.encode() + b"\0" + merged[name].encode() + b"\0")
    out.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
