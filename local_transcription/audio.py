"""audio normalization and channel handling with ffmpeg."""

import os
import subprocess
import tempfile
from pathlib import Path

import numpy as np

# config
SAMPLE_RATE = 16000
# a channel this many db quieter than the loudest one is treated as empty. 40 db leaves out
# silence and hiss but keeps a quiet mic, such as airpods', or someone who mostly listened
DEAD_CHANNEL_DB = 40.0
# channels whose waveforms correlate less than this carry different sources, such as
# audio hijack writing the mic on one side and the zoom app on the other
SPLIT_MAX_CORR = 0.2
# energy-based speech detection for a clean, single-person mic channel
VAD_FRAME_S = 0.1
# normal speech on the mic peaks near -22 db, background noise sits between -40 and -60 db
VAD_THRESHOLD_DB = -40.0
VAD_MIN_GAP_S = 0.8
VAD_MIN_SPEECH_S = 0.3
VAD_PAD_S = 0.2
# analyze reads the decoded audio this many frames at a time, so a long file never sits in memory
ANALYZE_BLOCK_FRAMES = 1 << 18
# keys and tokens ffmpeg has no use for, kept out of its environment
SECRET_ENV = ("ANTHROPIC_API_KEY", "WEMMICK_TOKEN", "HF_TOKEN", "HUGGING_FACE_HUB_TOKEN", "TODOIST_API_TOKEN")


# helpers
def _env():
    return {k: v for k, v in os.environ.items() if k not in SECRET_ENV}


def _run(cmd):
    result = subprocess.run(cmd, capture_output=True, env=_env())
    if result.returncode != 0:
        raise RuntimeError(result.stderr.decode(errors="replace").strip())
    return result.stdout


def probe(src):
    out = _run(["ffprobe", "-v", "error", "-select_streams", "a:0",
                "-show_entries", "stream=channels,sample_rate:format=duration",
                "-of", "default=nw=1", str(src)]).decode()
    info = dict(line.split("=", 1) for line in out.splitlines() if "=" in line)
    # an empty or unfinished file has no audio stream, or a duration of N/A
    if "channels" not in info or info.get("duration", "N/A") == "N/A":
        raise ValueError(f"{Path(src).name} has no audio in it")
    return {"channels": int(info["channels"]), "sample_rate": int(info["sample_rate"]),
            "duration": float(info["duration"])}


def decode(src, channels):
    # all channels as float32 at 16 khz, shape (samples, channels)
    raw = _run(["ffmpeg", "-v", "error", "-i", str(src), "-ar", str(SAMPLE_RATE),
                "-f", "f32le", "-"])
    return np.frombuffer(raw, dtype=np.float32).reshape(-1, channels)


def _mono_output(dst, pan=None):
    # ffmpeg options for one 16 khz mono wav output, of the channels in pan if given
    args = ["-af", f"pan=mono|c0={pan}"] if pan else []
    return args + ["-ac", "1", "-ar", str(SAMPLE_RATE), "-c:a", "pcm_s16le", str(dst)]


def _write_mono(src, dst, pan=None):
    _run(["ffmpeg", "-y", "-v", "error", "-i", str(src), *_mono_output(dst, pan)])


def _mix(info):
    """how normalize mixes a file down: a description, and the pan for it, or None for all."""
    if info["channels"] == 1:
        return "mono source", None
    desc = ", ".join(f"ch{i} {db:.1f} dB" for i, db in enumerate(info["levels"]))
    live = info["live"]
    if len(live) == info["channels"]:
        return f"downmix ({desc})", None
    return f"kept ch{live} ({desc})", "+".join(f"{1 / len(live):.4f}*c{i}" for i in live)


def _sums(src, channels):
    """frames, and per channel the sum, the sum of squares, and the sum of channel 0 times
    channel 1, read from ffmpeg in blocks. each block is float32, the sums float64."""
    count, total, squares, cross = 0, np.zeros(channels), np.zeros(channels), 0.0
    frame_bytes = 4 * channels
    with tempfile.TemporaryFile() as errors:
        process = subprocess.Popen(["ffmpeg", "-v", "error", "-i", str(src), "-ar", str(SAMPLE_RATE),
                                    "-f", "f32le", "-"], stdout=subprocess.PIPE, stderr=errors, env=_env())
        try:
            while raw := process.stdout.read(ANALYZE_BLOCK_FRAMES * frame_bytes):
                usable = len(raw) - len(raw) % frame_bytes
                block = np.frombuffer(raw[:usable], dtype=np.float32).reshape(-1, channels)
                count += len(block)
                total += block.sum(axis=0, dtype=np.float64)
                squares += np.square(block).sum(axis=0, dtype=np.float64)
                if channels == 2:
                    cross += float(np.dot(block[:, 0].astype(np.float64), block[:, 1]))
        finally:
            process.stdout.close()
            returncode = process.wait()
        if returncode != 0:
            errors.seek(0)
            raise RuntimeError(errors.read().decode(errors="replace").strip())
    return count, total, squares, cross


# main
def analyze(src):
    """probe a file and, for multichannel audio, measure per-channel levels and correlation.
    the audio streams through in blocks, so a long recording doesn't need gigabytes."""
    info = probe(src)
    info.update(levels=None, correlation=None, live=list(range(info["channels"])))
    if info["channels"] == 1:
        return info
    count, total, squares, cross = _sums(src, info["channels"])
    n = max(count, 1)
    levels = 20 * np.log10(np.sqrt(squares / n) + 1e-12)
    info["levels"] = [round(float(db), 1) for db in levels]
    info["live"] = [i for i, db in enumerate(levels) if db >= levels.max() - DEAD_CHANNEL_DB]
    if info["channels"] == 2:
        # pearson correlation from the running sums. a silent channel has none
        variance = squares - total ** 2 / n
        covariance = cross - total[0] * total[1] / n
        if variance.min() > 0:
            info["correlation"] = round(float(np.clip(covariance / np.sqrt(variance[0] * variance[1]), -1, 1)), 3)
    return info


def is_split(info):
    """true for stereo files whose two channels hold unrelated sources."""
    return info["channels"] == 2 and info["correlation"] is not None and \
        abs(info["correlation"]) < SPLIT_MAX_CORR


def normalize(src, dst, info=None):
    """convert any input to 16 khz mono 16-bit wav. near-silent channels are dropped
    instead of mixed in. returns the analysis with a short description added."""
    info = info or analyze(src)
    how, pan = _mix(info)
    _write_mono(src, dst, pan)
    return {**info, "channel_handling": how}


def prepare(src, dst, info=None, channel_files=None):
    """normalize, and write each of channel_files, a dict of channel number to path, as its
    own mono wav, all in one ffmpeg run, so the source is decoded once rather than once per
    file. returns what normalize does."""
    info = info or analyze(src)
    how, pan = _mix(info)
    cmd = ["ffmpeg", "-y", "-v", "error", "-i", str(src), *_mono_output(dst, pan)]
    for channel, path in (channel_files or {}).items():
        cmd += _mono_output(path, f"c{channel}")
    _run(cmd)
    return {**info, "channel_handling": how}


def extract_channel(src, dst, channel):
    """write a single channel as 16 khz mono wav."""
    _write_mono(src, dst, f"c{channel}")


def clip(src, start, end, channel=None):
    """a stretch of a recording as 16 khz mono wav bytes, one channel of it if given.
    seeking before the input skips decoding the rest, so this is quick even on a long file."""
    cmd = ["ffmpeg", "-v", "error", "-ss", f"{max(0, start):.3f}", "-t", f"{max(0, end - start):.3f}", "-i", str(src)]
    if channel is not None:
        cmd += ["-af", f"pan=mono|c0=c{channel}"]
    return _run(cmd + ["-ac", "1", "-ar", str(SAMPLE_RATE), "-c:a", "pcm_s16le", "-f", "wav", "-"])


def frame_energy(wav):
    """the level of each VAD_FRAME_S frame in db, and the duration in seconds."""
    import soundfile as sf

    samples, rate = sf.read(str(wav), dtype="float32")
    frame = int(VAD_FRAME_S * rate)
    n = len(samples) // frame
    energy = 10 * np.log10((samples[:n * frame].reshape(n, frame).astype(np.float64) ** 2).mean(axis=1) + 1e-12)
    return energy, len(samples) / rate


def energy_regions(wav, threshold_db=VAD_THRESHOLD_DB):
    """speech regions on a clean single-speaker channel, found by frame energy."""
    energy, duration = frame_energy(wav)
    active = np.flatnonzero(energy > threshold_db)
    regions = []
    for i in active:
        start, end = i * VAD_FRAME_S, (i + 1) * VAD_FRAME_S
        if regions and start - regions[-1][1] <= VAD_MIN_GAP_S:
            regions[-1][1] = end
        else:
            regions.append([start, end])
    return [(max(0.0, s - VAD_PAD_S), min(duration, e + VAD_PAD_S))
            for s, e in regions if e - s >= VAD_MIN_SPEECH_S]
