#!/usr/bin/env python3
"""Capture the identity demo through XCTest taps and simctl framebuffer screenshots."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time


MODES = {"light", "dark", "accessibility"}
SCREENS = {"agent-page", "bot-page", "memory-list", "list-end", "long-press", "edit-entry",
           "over-limit", "conflict", "personality-read", "personality-edit", "empty"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("udid")
    parser.add_argument("output", type=Path)
    parser.add_argument("--mode", action="append", choices=sorted(MODES))
    subset = parser.add_mutually_exclusive_group()
    subset.add_argument("--conflict-only", action="store_true")
    subset.add_argument("--personality-only", action="store_true")
    args = parser.parse_args()
    modes = set(args.mode or MODES)
    screens = SCREENS
    if args.conflict_only:
        screens = {"conflict"}
    if args.personality_only:
        screens = {"personality-read", "personality-edit"}
    root = Path(__file__).resolve().parents[2]
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    sim = ["xcrun", "simctl"]
    captured = set()

    with tempfile.TemporaryDirectory(prefix="id-shot-handoff-") as directory:
        handoff = Path(directory)
        log = handoff.with_name(handoff.name + ".log")
        env = dict(os.environ, TEST_RUNNER_HM_IDENTITY_SHOTS=str(handoff),
                   TEST_RUNNER_HM_IDENTITY_SHOT_MODES=",".join(sorted(modes)),
                   TEST_RUNNER_HM_IDENTITY_CONFLICT_ONLY="1" if args.conflict_only else "0",
                   TEST_RUNNER_HM_IDENTITY_PERSONALITY_ONLY="1" if args.personality_only else "0")
        command = ["bash", "Tests/UI/run-ui.sh", args.udid, "-collect-test-diagnostics", "never",
                   "-only-testing:HMUITests/BotIdentityUITests/testCaptureIdentityScreens"]
        print(f"Log: {log}", flush=True)
        with log.open("w") as stream:
            job = subprocess.Popen(command, cwd=root, env=env, stdout=stream, stderr=subprocess.STDOUT)
            try:
                while job.poll() is None:
                    for ready in sorted(handoff.glob("*.ready")):
                        mode, _, screen = ready.stem.partition("--")
                        done = ready.with_suffix(".done")
                        if done.exists():
                            continue
                        if mode not in modes or screen not in screens:
                            raise ValueError(f"Unexpected test checkpoint: {ready.name}")
                        png = ready.with_suffix(".png")
                        fallback = ready.with_suffix(".fallback")
                        if fallback.exists():
                            if not png.exists():
                                continue
                        else:
                            time.sleep(0.5)  # The final frame of a navigation or keyboard animation.
                            try:
                                subprocess.run(sim + ["io", args.udid, "screenshot", str(png)], check=True, timeout=5)
                            except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
                                png.unlink(missing_ok=True)
                                print(f"Using XCTest capture for {ready.stem}", flush=True)
                                fallback.touch()
                                continue
                        folder = output / mode
                        folder.mkdir(exist_ok=True)
                        shutil.copyfile(png, folder / (screen + ".png"))
                        captured.add((mode, screen))
                        done.touch()
                    time.sleep(0.15)
            finally:
                if job.poll() is None:
                    job.terminate()
                    job.wait()
    expected = len(modes) * len(screens)
    print(f"xcuitest rc={job.returncode}; captured {len(captured)}/{expected}")
    return job.returncode or int(len(captured) != expected)


if __name__ == "__main__":
    raise SystemExit(main())
