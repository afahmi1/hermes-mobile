"""Exercise an installed Debug build on a dedicated, booted demo simulator."""
import argparse
import json
from pathlib import Path
import subprocess
import time

from fixture import pages


def run(*args):
    return subprocess.check_output(args, text=True).strip()


def descendants(elements):
    for element in elements:
        yield element
        yield from descendants(element.get("children", []))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("udid")
    parser.add_argument("bundle")
    args = parser.parse_args()

    def axe(*command):
        return run("axe", *command, "--udid", args.udid)

    def snapshot():
        return list(descendants(json.loads(axe("describe-ui"))))

    def marker(rows):
        visible = [r for r in rows if (r.get("AXLabel") or "").startswith("Row ")
                   and 180 <= r["frame"]["y"] < 580]
        assert visible, "No visible fixture row"
        return min(visible, key=lambda r: r["frame"]["y"])

    def assert_position(before, rows):
        label = before["AXLabel"]
        after = next(r for r in rows if r.get("AXLabel") == label)
        delta = after["frame"]["y"] - before["frame"]["y"]
        print(f"{label.splitlines()[0]} moved {delta:.2f} pt", flush=True)
        assert abs(delta) <= 2, (label, before["frame"], after["frame"])

    container = run("xcrun", "simctl", "get_app_container", args.udid, args.bundle, "data")
    directory = Path(container) / "Documents" / "timeline-fixture"
    directory.mkdir(exist_ok=True)
    checkpoint = directory / "checkpoint"
    checkpoint.unlink(missing_ok=True)
    pages(directory, 300)
    run("xcrun", "simctl", "launch", "--terminate-running-process", args.udid, args.bundle,
        "-HMDemo", "1", "-HMDemoLive", "1", "-HMOpenChat", "default/demo-thermocline",
        "-HMDemoDir", str(directory), "-HMDemoHistoryReplay", "1", "-HMLogGeo", "YES")
    time.sleep(6)
    for _ in range(5):
        axe("swipe", "--start-x", "8", "--end-x", "8", "--start-y", "280", "--end-y", "650",
            "--duration", "0.65")
    time.sleep(2)
    before = marker(snapshot())
    pages(directory, 460)
    checkpoint.touch()
    time.sleep(3)
    assert_position(before, snapshot())
    axe("tap", "-x", "150", "-y", "815")
    time.sleep(1)
    assert_position(before, snapshot())

    for _ in range(24):
        rows = snapshot()
        if any(r.get("AXLabel") == "Load earlier messages" and 160 <= r["frame"]["y"] < 680 for r in rows):
            break
        axe("swipe", "--start-x", "8", "--end-x", "8", "--start-y", "220", "--end-y", "690",
            "--duration", "0.12")
    else:
        raise AssertionError("Load Earlier could not be reached")
    time.sleep(2)
    first = marker(snapshot())
    axe("tap", "--label", "Load earlier messages")
    time.sleep(1)
    assert_position(first, snapshot())
    latest = next(r["AXLabel"] for r in snapshot() if (r.get("AXLabel") or "").startswith("Jump to latest"))
    axe("tap", "--label", latest)
    time.sleep(2)
    assert any((r.get("AXLabel") or "").startswith("Row 460 scroll reference") and
               160 <= r["frame"]["y"] < 730 for r in snapshot()), "Latest missed the newest row"


if __name__ == "__main__":
    main()
