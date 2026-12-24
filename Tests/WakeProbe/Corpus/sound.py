"""Signal helpers for the corpus: WAV files, levels, and the room, pocket and noise stand-ins. 16 kHz mono floats."""
import wave

import numpy as np

RATE = 16_000


def read(path):
    with wave.open(str(path)) as file:
        assert file.getframerate() == RATE and file.getnchannels() == 1 and file.getsampwidth() == 2, path
        return np.frombuffer(file.readframes(file.getnframes()), dtype=np.int16).astype(np.float32) / 32768


def write(path, samples):
    path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(path), "wb") as file:
        file.setnchannels(1)
        file.setsampwidth(2)
        file.setframerate(RATE)
        file.writeframes((np.clip(samples, -1, 1) * 32767).round().astype(np.int16).tobytes())


def db(value):
    return 10 ** (value / 20)


def rms(samples):
    return float(np.sqrt(np.mean(np.square(samples, dtype=np.float64))) + 1e-12)


def trim(samples):
    """First and last sample above 3 percent of the peak, as Tests/VoiceEouProbe trims its clips."""
    loud = np.nonzero(np.abs(samples) > max(0.01, 0.03 * np.abs(samples).max()))[0]
    return (int(loud[0]), int(loud[-1]) + 1) if len(loud) else (0, len(samples))


def word_bounds(samples):
    """Where the word is in a one-second recording: the strongest stretch within 25 dB of its peak level, 40 ms wider."""
    frames = samples[: len(samples) // 320 * 320].reshape(-1, 320)
    power = np.mean(np.square(frames, dtype=np.float64), axis=1)
    loud = np.nonzero(power > power.max() * 10**-2.5)[0]
    stretches = np.split(loud, np.nonzero(np.diff(loud) > 6)[0] + 1)
    best = max(stretches, key=lambda s: power[s[0] : s[-1] + 1].sum())
    return max(0, (int(best[0]) - 2) * 320), min(len(samples), (int(best[-1]) + 3) * 320)


def speech_level(samples):
    """RMS over the 20 ms frames within 30 dB of the loudest one, so pauses do not count as quiet speech."""
    frames = samples[: len(samples) // 320 * 320].reshape(-1, 320)
    power = np.mean(np.square(frames, dtype=np.float64), axis=1)
    return float(np.sqrt(power[power > power.max() * 1e-3].mean()))


def to_level(samples, dbfs):
    return samples * (db(dbfs) / speech_level(samples))


def pink(count, random):
    """Noise with equal power per octave, RMS 1."""
    size = 1 << int(np.ceil(np.log2(max(count, 2))))
    spectrum = random.normal(size=size // 2 + 1) + 1j * random.normal(size=size // 2 + 1)
    spectrum /= np.sqrt(np.maximum(np.fft.rfftfreq(size, 1 / RATE), 20.0))
    noise = np.fft.irfft(spectrum, size)[:count]
    return (noise / rms(noise)).astype(np.float32)


def low_pass(samples, hertz):
    """Fourth-order roll-off, zero phase."""
    size = 1 << int(np.ceil(np.log2(len(samples) + RATE)))
    gain = 1 / np.sqrt(1 + (np.fft.rfftfreq(size, 1 / RATE) / hertz) ** 8)
    return np.fft.irfft(np.fft.rfft(samples, size) * gain, size)[: len(samples)].astype(np.float32)


def room(samples, random, decay=0.5, direct_db=0.0):
    """A made-up room: the direct sound, then noise that dies away by 60 dB in `decay` seconds, as loud in total as
    the direct sound when `direct_db` is 0. The direct sound keeps its place in time."""
    length = int(decay * RATE)
    tail = random.normal(size=length) * 10 ** (-3 * np.arange(length) / length)
    tail[: int(0.005 * RATE)] = 0
    tail *= db(-direct_db) / np.sqrt(np.sum(tail**2))
    tail[0] = 1
    size = 1 << int(np.ceil(np.log2(len(samples) + length)))
    wet = np.fft.irfft(np.fft.rfft(samples, size) * np.fft.rfft(tail, size), size)
    return wet[: len(samples)].astype(np.float32)


def looped(samples, start, count):
    """`count` samples of a recording from `start`, going round when it ends."""
    return samples[(start + np.arange(count)) % len(samples)]


def made_up_music(seconds, random):
    """Chords with overtones, a bass line and drums at 112 beats a minute, for a Mac without the system ringtones."""
    beat = int(RATE * 60 / 112)
    out = np.zeros(int(seconds * RATE), dtype=np.float32)
    roots = [220.0, 174.6, 261.6, 196.0]
    for index, start in enumerate(range(0, len(out) - beat, beat)):
        time = np.arange(beat) / RATE
        root = roots[index // 4 % 4]
        for step in (1, 1.26, 1.5):
            for overtone in (1, 2, 3, 4):
                out[start : start + beat] += 0.12 / overtone * np.sin(2 * np.pi * root * step * overtone * time) * np.exp(-2 * time)
        out[start : start + beat] += 0.3 * np.sin(2 * np.pi * root / 2 * time) * np.exp(-3 * time)
        out[start : start + beat] += 0.6 * np.sin(2 * np.pi * 60 * time * np.exp(-8 * time)) * np.exp(-12 * time)
        hat = random.normal(size=beat // 2) * np.exp(-60 * time[: beat // 2])
        out[start + beat // 2 : start + beat // 2 + len(hat)] += 0.15 * hat
    return out / np.abs(out).max() * 0.6
