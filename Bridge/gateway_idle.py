"""Is the Hermes gateway idle, so the bridge can be swapped without cutting a reply off?

The updaters used to read ``active_agents`` from ``gateway_state.json`` and nothing else. That number is only rewritten
when the gateway persists it, so it can stay above zero after the last unit of work ends (seen on a Windows gateway:
the file said 1 for days while the live gateway counted 0), and an updater then waits out its whole deadline.

This asks the running gateway first, through its control channel (the ``active-work`` verb, the same live answer
``hermes update`` uses), and falls back to the state file only when the gateway can't answer. With no gateway running
at all there is nothing to interrupt, so that counts as idle.

    python gateway_idle.py [--home DIR] --once [--json]   one sample; exit 0 when idle, 1 when busy
    python gateway_idle.py [--home DIR] --wait-minutes N   wait up to N minutes for three idle samples in a row;
                                                           prints progress, exit 0 when idle, 1 when it gave up

Windows runs it through ``Start-HermesMobile.ps1 -Service Idle`` so it gets Hermes's own Python and import path.
Output is plain lines on stdout only (Windows PowerShell 5.1 turns a native program's stderr into errors).
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import time
from collections import Counter
from pathlib import Path

SERVING = {"running", "degraded", "draining", "starting"}
SAMPLES = 3          # idle samples in a row before it counts as idle
INTERVAL = 10.0      # seconds between samples
PROGRESS_EVERY = 300.0


def default_home() -> Path:
    if os.environ.get("HERMES_HOME"):
        return Path(os.environ["HERMES_HOME"])
    if os.name == "nt" and os.environ.get("LOCALAPPDATA"):
        return Path(os.environ["LOCALAPPDATA"]) / "hermes"
    return Path.home() / ".hermes"


def _count(raw) -> int:
    try:
        return max(0, int(raw))
    except (TypeError, ValueError):
        return 0


def read_state(home: Path):
    """The gateway's state file: a dict, None when there is none, or "unreadable" (being rewritten, damaged)."""
    path = Path(home) / "gateway_state.json"
    try:
        raw = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        return None
    except OSError:
        return "unreadable"
    try:
        data = json.loads(raw)
    except ValueError:
        return "unreadable"
    return data if isinstance(data, dict) else "unreadable"


def _query_live(home: Path, verb: str, timeout: float):
    from gateway.control_socket import query_gateway_control  # Hermes's own client; needs hermes-agent importable
    return query_gateway_control(Path(home), verb, timeout=timeout)


def live_work(home: Path, query=None):
    """(count, units) from the running gateway, or None when it can't answer (old Hermes, no gateway, timeout)."""
    try:
        answer = (query or _query_live)(home, "active-work", 3.0)
    except Exception:
        return None
    if not isinstance(answer, dict) or "active_agents" not in answer:
        return None
    units = answer.get("active_work") or []
    return _count(answer.get("active_agents")), (units if isinstance(units, list) else [])


def _pid_alive(pid) -> bool:
    try:
        import bridge_process
    except ImportError:
        return True  # can't tell: assume the gateway is up so the state file's count is respected
    return bridge_process.pid_alive(pid)


def describe(units) -> str:
    kinds = Counter(str(u.get("kind") or "work") if isinstance(u, dict) else "work" for u in units or [])
    return ", ".join("%d %s" % (n, k) for k, n in sorted(kinds.items())) or "nothing listed"


def sample(home: Path, query=None, alive=None) -> dict:
    """One reading. ``busy`` is the number of units a restart would interrupt; ``source`` says who answered."""
    state = read_state(home)
    file_count = _count(state.get("active_agents")) if isinstance(state, dict) else None
    live = live_work(home, query)
    if live is not None:
        busy, units = live
        out = {"busy": busy, "source": "live", "file_count": file_count, "work": describe(units)}
        out["stale_file"] = bool(file_count and busy == 0)
        return out
    if state is None:
        return {"busy": 0, "source": "no-gateway", "file_count": None, "work": "no gateway_state.json"}
    if state == "unreadable":
        return {"busy": 1, "source": "state-file", "file_count": None, "work": "gateway_state.json unreadable"}
    pid = state.get("pid")
    running = state.get("gateway_state") in SERVING and pid is not None and (alive or _pid_alive)(pid)
    if not running:
        return {"busy": 0, "source": "not-running", "file_count": file_count,
                "work": "gateway not running (%s)" % (state.get("gateway_state") or "no state")}
    api = ((state.get("platforms") or {}).get("api_server") or {}).get("metrics") or {}
    listed = state.get("active_work")
    out = {"busy": file_count, "source": "state-file", "file_count": file_count,
           "work": describe(listed) if listed else "nothing listed"}
    # A count with no listed work and no API runs is what a stuck counter looks like from outside.
    out["looks_stuck"] = bool(file_count and not listed and not _count(api.get("active_runs")))
    return out


def wait_idle(home: Path, minutes: float, *, query=None, alive=None, clock=time.monotonic, sleep=time.sleep,
              say=print, samples: int = SAMPLES, interval: float = INTERVAL):
    """Wait for ``samples`` idle readings in a row, at most ``minutes``. Returns (idle, last reading).

    It always takes enough readings to decide (so ``minutes=0`` means "check now", not "give up at once"), reports
    progress every five minutes and whenever the busy count changes, and ends with one line saying why it stopped."""
    start = clock()
    deadline = start + max(float(minutes) * 60.0, (samples - 1) * interval)
    streak, last, last_note, stuck_all_along = 0, None, start, True
    while True:
        last = sample(home, query, alive)
        if last["busy"] == 0:
            streak += 1
            if streak >= samples:
                if last.get("stale_file"):
                    say("gateway_state.json says active_agents=%s, but the live gateway counts 0: the file is stale; "
                        "going ahead" % last["file_count"])
                say("Hermes is idle (%s)" % last["source"])
                return True, last
        else:
            if streak or last_note == start or clock() - last_note >= PROGRESS_EVERY:
                say("still busy: %s (%s, from %s)" % (last["busy"], last["work"], last["source"]))
                last_note = clock()
            streak = 0
        stuck_all_along = stuck_all_along and bool(last.get("looks_stuck"))
        if clock() >= deadline:
            break
        sleep(interval)
    waited = int(round((clock() - start) / 60.0))
    if stuck_all_along and last.get("source") == "state-file":
        say("Hermes never went idle after %d min, but the count looks stuck: gateway_state.json has said "
            "active_agents=%s the whole time while it lists no active work, the API server has no runs, and the "
            "gateway's control channel didn't answer. Restart the Hermes gateway from your own terminal "
            "(hermes gateway restart) and run the update again. Nothing changed." % (waited, last["file_count"]))
    else:
        say("Hermes never went idle after %d min (last: %s busy, %s, from %s). Nothing changed; run the update "
            "again when it is idle." % (waited, last["busy"], last["work"], last["source"]))
    return False, last


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description="Wait until the Hermes gateway is idle.")
    p.add_argument("--home", type=Path, default=None)
    p.add_argument("--once", action="store_true", help="one reading, no waiting")
    p.add_argument("--json", action="store_true", help="with --once: print the reading as JSON")
    p.add_argument("--wait-minutes", type=float, default=180.0)
    args = p.parse_args(argv)
    home = args.home or default_home()

    def say(line):
        print(line, flush=True)

    if args.once:
        reading = sample(home)
        say(json.dumps(reading) if args.json else
            ("idle" if reading["busy"] == 0 else "busy: %s (%s)" % (reading["busy"], reading["work"]))
            + " [%s]" % reading["source"])
        return 0 if reading["busy"] == 0 else 1
    idle, _ = wait_idle(home, args.wait_minutes, say=say)
    return 0 if idle else 1


if __name__ == "__main__":
    sys.exit(main())
