"""Audio sources yielding mono PCM16 chunks: WAV files (real-time paced or
fast) and the live microphone (optional `voice` extra)."""

from __future__ import annotations

import array
import asyncio
import os
import wave
from pathlib import Path
from time import monotonic
from typing import AsyncIterator

CHUNK_MS = 30


def _check_header(w: wave.Wave_read, channel: int | None) -> None:
    if w.getsampwidth() != 2:
        raise ValueError("only 16-bit PCM WAV is supported")
    if w.getframerate() <= 0:
        raise ValueError("WAV sample rate must be positive")
    if channel is not None and (type(channel) is not int or not 1 <= channel <= w.getnchannels()):
        raise ValueError(f"choose a channel from 1 to {w.getnchannels()} for this WAV")


def _voice_path(path: str | Path) -> str | Path:
    # PowerShell can pass ~ through to --voice-file. Keep explicit ./~/ paths literal.
    return Path(path).expanduser() if str(path).startswith(("~/", "~" + os.sep)) else path


def check_wav_channel(path: str | Path, channel: int) -> None:
    """Check the choice before starting a CLI session. Recheck at playback if the file changed."""
    try:
        with wave.open(str(_voice_path(path)), "rb") as w:
            _check_header(w, channel)
    except (OSError, EOFError, wave.Error, RuntimeError) as exc:
        # wave can raise RuntimeError while skipping a chunk past the RIFF boundary.
        raise ValueError("cannot read the WAV header. Check --voice-file") from exc


def read_wav(path: str | Path, *, channel: int | None = None) -> tuple[bytes, int]:
    """Return mono PCM16 and its rate. Select one channel (1-based) or mix them all."""
    with wave.open(str(path), "rb") as w:
        _check_header(w, channel)
        rate = w.getframerate()
        ch = w.getnchannels()
        frames = w.getnframes()
        data = w.readframes(frames)
        if len(data) != frames * ch * 2:
            raise ValueError("truncated PCM WAV: audio ends before the declared frame count")
        # getnframes() rounds down. A further read stays inside the WAV data chunk.
        if w.readframes(1):
            raise ValueError("truncated PCM WAV: incomplete final frame")
    if ch == 1:
        return data, rate
    if channel is not None:
        return memoryview(data).cast("h")[channel - 1 :: ch].tobytes(), rate
    samples = array.array("h")
    samples.frombytes(data)
    mono = array.array("h", (sum(samples[i : i + ch]) // ch for i in range(0, len(samples), ch)))
    return mono.tobytes(), rate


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
    path: str | Path, realtime: bool = True, chunk_ms: int = CHUNK_MS, *, channel: int | None = None
) -> AsyncIterator[tuple[bytes, int]]:
    source = _voice_path(path)
    try:
        pcm, rate = read_wav(source, channel=channel)
    except OSError as exc:
        # Keep the user's spelling in errors so a profile name cannot break redirected output.
        if exc.filename == str(source):
            exc.filename = str(path)
        raise
    # At least one sample: below 34 Hz a 30 ms chunk rounds down to none.
    step = max(1, rate * chunk_ms // 1000) * 2
    started = monotonic() if realtime else 0.0
    for i in range(0, len(pcm), step):
        if realtime:
            # Include consumer time and pace the final chunk by its actual sample count.
            deadline = started + min(i + step, len(pcm)) / (2 * rate)
            await asyncio.sleep(max(0.0, deadline - monotonic()))
        yield pcm[i : i + step], rate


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
