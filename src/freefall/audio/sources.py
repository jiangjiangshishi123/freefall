"""Audio sources yielding mono PCM16 chunks: WAV files (real-time paced or
fast) and the live microphone (optional `voice` extra)."""

from __future__ import annotations

import array
import asyncio
import os
import stat
import wave
from pathlib import Path
from time import monotonic
from typing import AsyncIterator

CHUNK_MS = 30


def _check_header(w: wave.Wave_read) -> None:
    if w.getsampwidth() != 2:
        raise ValueError("only 16-bit PCM WAV is supported")
    if w.getframerate() <= 0:
        raise ValueError("WAV sample rate must be positive")


def _read_frames(w: wave.Wave_read, count: int, *, last: bool = False) -> bytes:
    data = w.readframes(count)
    if len(data) != count * w.getnchannels() * 2:
        raise ValueError("truncated PCM WAV: audio ends before the declared frame count")
    # getnframes() rounds down. A further read stays inside the WAV data chunk.
    if last and w.readframes(1):
        raise ValueError("truncated PCM WAV: incomplete final frame")
    return data


def _check_tail(w: wave.Wave_read) -> None:
    """Validate the declared end before playback. Seeking alone can succeed past EOF."""
    frames = w.getnframes()
    try:
        if frames:
            w.setpos(frames - 1)
        _read_frames(w, min(1, frames), last=True)
    except RuntimeError as exc:
        # wave rejects a seek past the enclosing RIFF chunk even before the read.
        raise ValueError("truncated PCM WAV: data extends past the RIFF boundary") from exc
    w.rewind()


def _mono(data: bytes, ch: int) -> bytes:
    if ch == 1:
        return data
    samples = array.array("h")
    samples.frombytes(data)
    mono = array.array("h", (sum(samples[i : i + ch]) // ch for i in range(0, len(samples), ch)))
    return mono.tobytes()


def read_wav(path: str | Path) -> tuple[bytes, int]:
    """Return (mono PCM16LE bytes, sample_rate). Reject incomplete frames before transcription."""
    with wave.open(str(path), "rb") as w:
        _check_header(w)
        data = _read_frames(w, w.getnframes(), last=True)
        return _mono(data, w.getnchannels()), w.getframerate()


def write_wav(path: str | Path, pcm: bytes, rate: int) -> None:
    if rate <= 0:
        raise ValueError("WAV sample rate must be positive")
    if len(pcm) % 2:
        raise ValueError("PCM16 audio must contain whole samples")
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(pcm)


def resample(pcm: bytes, src: int, dst: int) -> bytes:
    """Linear resampling of mono PCM16, good enough for speech."""
    if src == dst:
        return pcm
    s = array.array("h")
    s.frombytes(pcm)
    n = int(len(s) * dst / src)
    if src > dst > 0 and src % dst == 0:
        # Every output lands on an input sample. Keep the same floor length.
        step = src // dst
        return s[: n * step : step].tobytes()
    out = array.array("h", [0]) * n
    if 2 * src == 3 * dst:
        # 24 kHz to 16 kHz: each triple yields its first sample and the midpoint
        # of the other two. A trailing pair contributes only its first sample.
        out[::2] = s[:-1:3]
        for i, a, b in zip(range(1, n, 2), s[1::3], s[2::3]):
            out[i] = int((a + b) / 2)  # truncate toward zero, including negative halves
        return out.tobytes()
    for i in range(n):
        pos = i * src / dst
        j = int(pos)
        frac = pos - j
        a = s[j] if j < len(s) else 0
        b = s[j + 1] if j + 1 < len(s) else a
        out[i] = int(a + (b - a) * frac)
    return out.tobytes()


async def wav_chunks(
    path: str | Path, realtime: bool = True, chunk_ms: int = CHUNK_MS
) -> AsyncIterator[tuple[bytes, int]]:
    # PowerShell can pass ~ through to --voice-file. Keep explicit ./~/ paths literal.
    source = Path(path).expanduser() if str(path).startswith(("~/", "~" + os.sep)) else path
    try:
        with open(source, "rb") as file, wave.open(file, "rb") as w:
            initial = os.fstat(file.fileno()) if file.seekable() else None
            _check_header(w)
            rate, channels, frames = w.getframerate(), w.getnchannels(), w.getnframes()
            if initial and stat.S_ISREG(initial.st_mode):
                _check_tail(w)
                buffered = None
                if realtime:
                    await asyncio.sleep(0)  # cancellation can stop here before any mixing
            else:
                # Forward-only inputs still need complete validation before replay.
                buffered = _mono(_read_frames(w, frames, last=True), channels)

            step = max(1, rate * chunk_ms // 1000)  # at least one sample below 34 Hz
            started = monotonic() if realtime else 0.0
            for start in range(0, frames, step):
                end = min(start + step, frames)
                if buffered is None:
                    pcm = _mono(_read_frames(w, end - start), channels)
                else:
                    pcm = buffered[2 * start : 2 * end]
                if realtime:
                    # Include the read, mixing and consumer time in each sample deadline.
                    await asyncio.sleep(max(0.0, started + end / rate - monotonic()))
                if buffered is None and initial is not None:
                    current = os.fstat(file.fileno())
                    if current.st_size != initial.st_size or current.st_mtime_ns != initial.st_mtime_ns:
                        raise ValueError("WAV file changed during playback")
                yield pcm, rate
    except OSError as exc:
        # Keep the user's spelling in errors so a profile name cannot break redirected output.
        if exc.filename == str(source):
            exc.filename = str(path)
        raise


async def mic_chunks(rate: int = 16000, chunk_ms: int = CHUNK_MS) -> AsyncIterator[tuple[bytes, int]]:
    """Live microphone via sounddevice (pip install 'freefall[voice]')."""
    try:
        import sounddevice as sd
    except ImportError as exc:  # pragma: no cover - optional
        raise RuntimeError("live mic needs the voice extra: pip install 'freefall[voice]'") from exc
    loop = asyncio.get_running_loop()
    q: asyncio.Queue[bytes] = asyncio.Queue()

    def cb(indata, frames, t, status):  # pragma: no cover - needs hardware
        loop.call_soon_threadsafe(q.put_nowait, bytes(indata))

    blocksize = rate * chunk_ms // 1000
    with sd.RawInputStream(samplerate=rate, channels=1, dtype="int16", blocksize=blocksize, callback=cb):
        while True:
            yield await q.get(), rate
