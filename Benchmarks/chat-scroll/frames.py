"""Count movement reversals and possible replacements in iPhone 18 Pro chat recordings."""
import subprocess
import sys

import numpy as np


def measure(path):
    raw = subprocess.check_output([
        "ffmpeg", "-loglevel", "error", "-i", path, "-vf",
        "fps=30,scale=402:874,crop=360:480:20:220", "-pix_fmt", "gray", "-f", "rawvideo", "-"
    ])
    frames = np.frombuffer(raw, np.uint8).reshape(-1, 480, 360)
    profiles = frames.mean(axis=2)
    shifts = []
    replacements = 0
    for index, (first, second) in enumerate(zip(profiles, profiles[1:])):
        spectrum = np.fft.rfft(first - first.mean()) * np.fft.rfft(second - second.mean()).conj()
        correlation = np.fft.irfft(spectrum / np.maximum(abs(spectrum), 1e-9))
        peak = int(np.argmax(correlation))
        shift = peak if peak <= 240 else peak - 480
        difference = np.abs(frames[index].astype(float) - frames[index + 1]).mean()
        replacements += int(difference > 8 and correlation[peak] < 0.2)
        shifts.append(shift if correlation[peak] >= 0.2 else 0)

    reversals = 0
    for index in range(2, len(shifts)):
        trend = np.median(shifts[max(0, index - 5):index])
        current = shifts[index]
        reversals += int(abs(trend) >= 2 and abs(current) >= 2 and trend * current < 0)
    print(f"{path}: {len(frames)} frames, {reversals} reversals, {replacements} possible replacements")


if __name__ == "__main__":
    for recording in sys.argv[1:]:
        measure(recording)
