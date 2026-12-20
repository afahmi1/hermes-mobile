#!/usr/bin/env python3
"""Measure a simulator main-mixer WAV against the delivered PCM (requires NumPy and SciPy).

Updates the alignment using 20 ms speech-bearing windows, not an absolute silence threshold in
the recording. An offset jump locates audio added/lost by the player, not pauses from the voice.
Very short changes and changes spanning source silence are limited by the alignment resolution.
"""
import argparse
import json
from math import gcd
from pathlib import Path

import numpy as np
from scipy.io import wavfile
from scipy.signal import fftconvolve, resample_poly

RATE = 24_000
WINDOW = 480


def read(path):
    rate, samples = wavfile.read(path)
    if samples.ndim == 2:
        samples = samples[:, 0]
    pcm = samples.astype(np.float64) / (32768 if samples.dtype == np.int16 else 1)
    divisor = gcd(rate, RATE)
    if rate != RATE:
        pcm = resample_poly(pcm, RATE // divisor, rate // divisor)
    return pcm


def echo_parity(clean, echo):
    """Strip only the differing idle time. Compare every native mixer sample across the rendered speech."""
    source_identical = (clean / "wire.wav").read_bytes() == (echo / "wire.wav").read_bytes()
    rate, a = wavfile.read(clean / "mixer.wav")
    other_rate, b = wavfile.read(echo / "mixer.wav")
    if rate != other_rate or a.shape[1:] != b.shape[1:]:
        raise ValueError("Mixer formats differ")
    a = a.reshape(len(a), -1).astype(np.int32)
    b = b.reshape(len(b), -1).astype(np.int32)
    best = np.argmax(fftconvolve(b[:, 0], a[::-1, 0]))
    shift = int(best) - len(a) + 1
    start, end = max(0, -shift), min(len(a), len(b) - shift)
    a = a[start:end]
    b = b[start + shift:end + shift]
    active = np.flatnonzero(np.any((np.abs(a) > 8) | (np.abs(b) > 8), axis=1))
    if not len(active):
        raise ValueError("No rendered speech to compare")
    active = slice(active[0], active[-1] + 1)
    delta = a[active] - b[active]
    return {"source_identical": source_identical, "native_rate": rate, "channels": a.shape[1],
            "compared_samples": delta.size, "different_samples": int(np.count_nonzero(delta)),
            "max_difference_lsb": int(np.max(np.abs(delta))), "rmse_lsb": float(np.sqrt(np.mean(delta.astype(float) ** 2)))}


def measure(case):
    source = read(case / "wire.wav")
    rendered = read(case / "mixer.wav")
    energies = np.r_[0, np.cumsum(rendered ** 2)]
    energies = np.maximum(energies[WINDOW:] - energies[:-WINDOW], 1e-12)
    matches, strong = [], []
    for pos in range(0, len(source) - WINDOW + 1, WINDOW):
        chunk = source[pos:pos + WINDOW]
        energy = chunk @ chunk
        if energy < WINDOW * .001 ** 2:
            continue
        strong.append(pos)
        corr = fftconvolve(rendered, chunk[::-1], mode="valid")
        normalized = corr / np.sqrt(energies * energy)
        best = int(np.argmax(normalized))
        if normalized[best] >= .90 and corr[best] / energy >= .1:
            matches.append((pos, best - pos, float(corr[best] / energy)))
    if not matches:
        return {"source_ms": len(source) / 24, "missing_ms": len(source) / 24,
                "inserted_ms": None, "gain_steps": None, "matched_windows": 0}
    # Keep consistent alignments of at least two windows. Isolated periodic lookalikes are not edits.
    runs = []
    for pos, offset, gain in matches:
        if not runs or abs(offset - runs[-1][-1][1]) > 4:
            runs.append([])
        runs[-1].append((pos, offset, gain))
    runs = [run for run in runs if len(run) >= 2]
    if not runs:
        raise ValueError(f"No stable waveform alignment: {case}")
    wire = json.loads((case / "wire.json").read_text())
    boundaries = [e["offset"] for e in wire["events"] if e["type"] == "sentence_start"]
    offsets = [int(np.median([item[1] for item in run])) for run in runs]
    changes = []
    for index, (prev, curr) in enumerate(zip(runs, runs[1:])):
        change = offsets[index + 1] - offsets[index]
        left, right = prev[-1][0] + WINDOW, curr[0][0]
        if abs(change) > 4:
            changes.append({"after_ms": left / 24, "before_ms": right / 24, "delta_ms": change / 24,
                            "within_piece": not any(left - WINDOW <= b <= right for b in boundaries[1:])})
    leading = runs[0][0][0] - strong[0]
    trailing = strong[-1] - runs[-1][-1][0]
    gains = [float(20 * np.log10(item[2])) for run in runs for item in run]
    # Count persistent gain steps of 3 dB or more, excluding source silence and single-window outliers.
    steps = []
    stable = float(np.median(gains[:3]))
    for i in range(1, len(gains) - 2):
        next_gain = float(np.median(gains[i:i + 3]))
        if abs(next_gain - stable) >= 3:
            steps.append(round(next_gain - stable, 2))
            stable = next_gain
    return {"source_ms": len(source) / 24, "missing_ms": (leading + trailing) / 24 + sum(
                max(0, -c["delta_ms"]) for c in changes),
            "inserted_ms": sum(c["delta_ms"] for c in changes if c["within_piece"] and c["delta_ms"] > 0),
            "gain_steps": steps, "gain_range_db": [round(float(min(gains)), 2), round(float(max(gains)), 2)],
            "matched_windows": sum(map(len, runs)), "audible_source_windows": len(strong), "alignment_changes": changes}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compare-echo", type=Path, nargs=2, metavar=("CLEAN", "ECHO"))
    parser.add_argument("paths", type=Path, nargs="*")
    args = parser.parse_args()
    result = {str(path): measure(path) for path in args.paths}
    if args.compare_echo:
        result["echo_parity"] = echo_parity(*args.compare_echo)
    print(json.dumps(result, indent=2))
