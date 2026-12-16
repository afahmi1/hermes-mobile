#!/usr/bin/env python3
"""Turns the scroll probe's frame logs into one number per scroll invariant (docs/scroll-gate.md).

Usage: scroll_gate.py <probe dir> [--json-only]
Reads <dir>/{a,b,c,d,e}.jsonl written by the app's DEBUG ScrollProbe. Prints one JSON object and exits 1 when any
limit is broken, 2 when a scenario log is missing or there are no usable frame pairs.

Per frame pair the probe gives the row positions on screen (window y) and every contentOffset write in between,
with its source: f finger, d iOS deceleration or bounce, l UIKit layout compensation, a app or SwiftUI code,
A an animated scroll the app asked for. Motion the gesture explains is minus the f and d offset change. What is
left (U) is motion nobody asked for: a layout shift or an app move.
"""
import json
import os
import sys

LIMITS = {
    "i1_app_moves_touching": 0,
    "i2_parked_drift_pt": 1.0,
    # A jump bigger than the probe's window (500 pt past the band) shows up as a lost row, not as drift.
    "i2_parked_row_lost_frames": 0,
    "i3_reversal_frames": 0,
    "i3_max_unexplained_pt": 1.0,
    "i4_pin_error_frames": 0,
    "i4_oscillations": 0,
    "i5_size_bounces": 0,
}
SCENARIOS = "abcde"
# Seconds between two pinned moves that still read as one back-and-forth.
OSCILLATION_WINDOW = 0.5
# A frame that took this long (ms) dropped at least two 60 Hz frames. Reported, never a limit: the simulator's
# timing depends on the Mac's load. A gap over a second is the app not drawing (background), not a stall.
LONG_FRAME_MS = 50.0


def load(path):
    frames = []
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                frames.append(json.loads(line))
            except json.JSONDecodeError:
                pass  # a line cut by app.terminate()
    return frames


def active(fr):
    return bool(fr.get("tr") or fr.get("dg") or fr.get("dc") or fr.get("fd"))


def rows(fr):
    return {r[0]: r for r in fr.get("r", [])}


def write_sum(fr, kinds):
    return sum(w[2] - w[1] for w in fr.get("w", []) if w[0] in kinds)


def reference(prev, cur):
    """The row present in both frames nearest the top of the visible band."""
    a, b = rows(prev), rows(cur)
    common = [k for k in a if k in b]
    if not common:
        return None
    top = prev.get("vt", 0)
    return min(common, key=lambda k: abs(a[k][1] - top))


def analyze(frames, name):
    out = {"frames": len(frames), "app_writes_touching": 0, "layout_writes_touching": 0, "app_moves_touching": 0,
           "reversal_frames": 0, "max_unexplained_pt": 0.0, "jump_frames": 0, "parked_drift_pt": 0.0,
           "parked_lost": 0, "pin_error_frames": 0, "max_pin_error_pt": 0.0, "oscillations": 0,
           "size_bounces": 0, "edge_bounces": 0, "long_frames": 0, "p99_frame_ms": 0.0,
           "writes_by_caller": {}, "examples": []}
    view = [f for f in frames if "o" in f]
    if len(view) < 2:
        return out
    gaps = sorted(1000 * (b["t"] - a["t"]) for a, b in zip(view, view[1:]) if b["t"] - a["t"] < 1)
    if gaps:
        out["long_frames"] = sum(1 for g in gaps if g > LONG_FRAME_MS)
        out["p99_frame_ms"] = round(gaps[min(len(gaps) - 1, int(len(gaps) * 0.99))], 1)
    app_anim = False
    park_ref = None          # (row id, window y) pairs held while parked
    pin_dir = 0
    lag = 0
    last_pin_move = -float("inf")
    for prev, cur in zip(view, view[1:]):
        writes = cur.get("w", [])
        if any(w[0] == "A" for w in writes):
            app_anim = True
        moving = active(prev) or active(cur)
        if not moving and not cur.get("w"):
            app_anim = False
        for w in writes:
            if w[0] in "alA":
                key = w[0] + " " + w[3][:90]
                out["writes_by_caller"][key] = out["writes_by_caller"].get(key, 0) + 1
        gesture = -write_sum(cur, "fd") if not app_anim else 0.0
        app_dy = write_sum(cur, "aA") + (write_sum(cur, "d") if app_anim else 0.0)
        ref = reference(prev, cur)
        d_screen = None
        if ref is not None:
            d_screen = rows(cur)[ref][1] - rows(prev)[ref][1]
        unexplained = (d_screen - gesture) if d_screen is not None else None
        # I1 and I3: only while a finger is down or a flick is still moving the list.
        if moving and not app_anim:
            app_w = [w for w in writes if w[0] == "a" and abs(w[2] - w[1]) > 0.5]
            out["app_writes_touching"] += len(app_w)
            out["layout_writes_touching"] += sum(1 for w in writes if w[0] == "l" and abs(w[2] - w[1]) > 0.5)
            if app_w and unexplained is not None and abs(unexplained) > 0.5:
                out["app_moves_touching"] += len(app_w)
            if unexplained is not None:
                if abs(unexplained) > out["max_unexplained_pt"]:
                    out["max_unexplained_pt"] = round(abs(unexplained), 2)
                if abs(unexplained) > LIMITS["i3_max_unexplained_pt"]:
                    out["jump_frames"] += 1
                    if len(out["examples"]) < 12:
                        out["examples"].append({"t": cur["t"], "row": ref, "screen": round(d_screen, 2),
                                                "gesture": round(gesture, 2), "writes": writes[:4]})
                if abs(gesture) >= 0.5 and d_screen * gesture < 0 and abs(d_screen) > 0.5:
                    out["reversal_frames"] += 1
        # I2: parked in history, nothing touching it.
        parked = not moving and not cur.get("fo") and not prev.get("fo") and not app_anim
        if parked:
            r = rows(cur)
            if park_ref is None:
                top = cur.get("vt", 0)
                crossing = [x for x in r.values() if x[1] <= top < x[1] + x[3]]
                below = sorted((x for x in r.values() if x[1] > top), key=lambda x: x[1])
                park_ref = [(x[0], x[1]) for x in (crossing[:1] + below[:1])]
            else:
                for rid, y in park_ref:
                    if rid in r:
                        drift = abs(r[rid][1] - y)
                        if drift > out["parked_drift_pt"]:
                            out["parked_drift_pt"] = round(drift, 2)
                            if drift > LIMITS["i2_parked_drift_pt"] and len(out["examples"]) < 12:
                                out["examples"].append({"t": cur["t"], "parked_row": rid, "drift": round(r[rid][1] - y, 2),
                                                        "writes": writes[:4]})
                    elif r:
                        out["parked_lost"] += 1
        else:
            park_ref = None
        # I4: following at the bottom with no finger: the end of the content stays on the band's bottom edge.
        if cur.get("fo") and not moving and not app_anim:
            end = max(-cur["it"], cur["c"] + cur["ib"] - cur["b"])
            err = abs(end - cur["o"])
            out["max_pin_error_pt"] = max(out["max_pin_error_pt"], round(err, 2))
            lag = lag + 1 if err > 2 else 0
            if lag > 2:
                out["pin_error_frames"] += 1
            step = cur["o"] - prev["o"]
            if abs(step) > 0.5:
                direction = 1 if step > 0 else -1
                # An oscillation is a back-and-forth while pinned. Two correct compensations a second apart,
                # one from a row reflow and one from the composer growing, are not one.
                if (pin_dir and direction != pin_dir and abs(cur["c"] - prev["c"]) < 0.5
                        and cur["t"] - last_pin_move < OSCILLATION_WINDOW):
                    out["oscillations"] += 1
                pin_dir = direction
                last_pin_move = cur["t"]
            else:
                lag = 0
                pin_dir = 0
        # I5: the offset left the content's range. Only a finger past an edge or a flick into one may do that.
        lo = -cur["it"]
        hi = max(lo, cur["c"] + cur["ib"] - cur["b"])
        plo = -prev["it"]
        phi = max(plo, prev["c"] + prev["ib"] - prev["b"])
        out_now = cur["o"] < lo - 0.5 or cur["o"] > hi + 0.5
        out_before = prev["o"] < plo - 0.5 or prev["o"] > phi + 0.5
        if out_now and not out_before:
            toward = (cur["o"] - prev["o"]) * (1 if cur["o"] > hi else -1) > 0
            if cur.get("tr") or cur.get("dg") or (cur.get("dc") and toward and write_sum(cur, "d") != 0):
                out["edge_bounces"] += 1
            else:
                out["size_bounces"] += 1
                if len(out["examples"]) < 12:
                    out["examples"].append({"t": cur["t"], "bounce": round(cur["o"], 1), "range": [round(lo, 1), round(hi, 1)],
                                            "content": [prev["c"], cur["c"]], "writes": writes[:4]})
    return out


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    folder = sys.argv[1]
    wanted = SCENARIOS
    if "--scenarios" in sys.argv:
        wanted = sys.argv[sys.argv.index("--scenarios") + 1].replace(",", "")
    per = {}
    missing = []
    insufficient = []
    for s in wanted:
        p = os.path.join(folder, s + ".jsonl")
        if not os.path.exists(p):
            missing.append(s)
            continue
        frames = load(p)
        if sum("o" in f and bool(f.get("r")) for f in frames) < 2:
            insufficient.append(s)
        per[s] = analyze(frames, s)
    total = {
        "i1_app_moves_touching": sum(v["app_moves_touching"] for v in per.values()),
        "i1_app_writes_touching_raw": sum(v["app_writes_touching"] for v in per.values()),
        "i1_layout_writes_touching": sum(v["layout_writes_touching"] for v in per.values()),
        "i2_parked_drift_pt": max([v["parked_drift_pt"] for v in per.values()] or [0]),
        "i2_parked_row_lost_frames": sum(v["parked_lost"] for v in per.values()),
        "i3_reversal_frames": sum(v["reversal_frames"] for v in per.values()),
        "i3_max_unexplained_pt": max([v["max_unexplained_pt"] for v in per.values()] or [0]),
        "i3_jump_frames": sum(v["jump_frames"] for v in per.values()),
        "i4_pin_error_frames": per.get("d", {}).get("pin_error_frames", 0),
        "i4_max_pin_error_pt": per.get("d", {}).get("max_pin_error_pt", 0),
        "i4_oscillations": per.get("d", {}).get("oscillations", 0),
        "i5_size_bounces": sum(v["size_bounces"] for v in per.values()),
        "i5_edge_bounces_allowed": sum(v["edge_bounces"] for v in per.values()),
        "long_frames": sum(v["long_frames"] for v in per.values()),
        "p99_frame_ms": max([v["p99_frame_ms"] for v in per.values()] or [0]),
    }
    broken = [k for k, limit in LIMITS.items() if total.get(k, 0) > limit]
    if missing:
        broken.append("missing:" + ",".join(missing))
    if insufficient:
        broken.append("insufficient:" + ",".join(insufficient))
    if "--xctest-failed" in sys.argv:
        broken.append("xctest")
    report = {"pass": not broken, "broken": broken, "limits": LIMITS, **total,
              "scenarios": {k: {x: y for x, y in v.items() if x != "examples" or "--json-only" not in sys.argv}
                            for k, v in per.items()}}
    print(json.dumps(report, indent=1, sort_keys=False))
    if missing or insufficient:
        return 2
    return 0 if not broken else 1


if __name__ == "__main__":
    sys.exit(main())
