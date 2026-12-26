"""The same valid 16-bit recording should work on every supported Python."""

import asyncio
import builtins
import struct
import sys
import wave
from types import SimpleNamespace
from unittest.mock import AsyncMock
from uuid import UUID

import pytest

from freefall import audio, cli
from freefall.audio.sources import read_wav, wav_chunks
from freefall.audio.voice import VoicePipeline
from freefall.config import Config

PCM = UUID("00000001-0000-0010-8000-00aa00389b71").bytes_le
FLOAT = UUID("00000003-0000-0010-8000-00aa00389b71").bytes_le


def chunk(tag, data):
    return tag + struct.pack("<I", len(data)) + data + bytes(len(data) % 2)


def format_block(rate, channels, *, bits=16, subtype=PCM, extension=22, valid=16, align=None):
    width = align if align is not None else channels * (bits // 8)
    base = struct.pack("<HHIIHH", 0xFFFE, channels, rate, rate * width, width, bits)
    return base + struct.pack("<HHI", extension, valid, (1 << channels) - 1) + subtype


def recording(fmt, data):
    return chunk(
        b"RIFF", b"WAVE" + chunk(b"JUNK", b"odd") + chunk(b"fmt ", fmt) + chunk(b"data", data) + chunk(b"LIST", b"end")
    )


@pytest.mark.parametrize("rate", [11025, 16000, 48000])
@pytest.mark.parametrize("frame", [(1001,), (-3000, 1001), (-32768, 1, 2, 32767)])
def test_same_samples_and_block_boundaries_for_ordinary_and_extensible_pcm(tmp_path, rate, frame):
    channels = len(frame)
    path = tmp_path / "声道.wav"
    fmt = format_block(rate, channels)
    count = rate // 5 + 1
    samples = struct.pack("<" + "h" * channels, *frame) * count
    expected = struct.pack("<h", sum(frame) // channels) * count

    async def replay():
        return [item async for item in wav_chunks(path, realtime=False)]

    step = max(1, rate * 30 // 1000) * 2
    for header in (b"\x01\x00" + fmt[2:16], fmt, format_block(rate, channels, extension=24) + b"xx"):
        path.write_bytes(recording(header, samples))
        assert read_wav(path) == (expected, rate)
        assert asyncio.run(replay()) == [(expected[i : i + step], rate) for i in range(0, len(expected), step)]


def test_voice_pipeline_receives_one_complete_mixed_utterance(tmp_path):
    path = tmp_path / "speech.wav"
    path.write_bytes(recording(format_block(16000, 2), struct.pack("<hh", 3200, 4800) * 1920))
    engine = AsyncMock()
    engine.transcribe.return_value = "open notes"
    finals = []
    pipeline = VoicePipeline(engine, None, partial_every_s=600, on_final=finals.append)
    asyncio.run(pipeline.run(wav_chunks(path, realtime=False)))
    engine.transcribe.assert_awaited_once_with(struct.pack("<h", 4000) * 1920, 16000)
    assert finals == ["open notes"]


@pytest.mark.parametrize("subtype", [PCM, FLOAT])
def test_cli_file_request_never_delivers_an_unsupported_subtype(tmp_path, monkeypatch, subtype):
    path = tmp_path / "recording.wav"
    path.write_bytes(recording(format_block(16000, 2, subtype=subtype), struct.pack("<hh", 3200, 4800) * 1920))
    engine = SimpleNamespace(name="fixture", transcribe=AsyncMock(return_value="open notes"))
    monkeypatch.setattr(audio, "make_stt", lambda *_: engine)
    args = cli.build_parser().parse_args(["run", "--voice-file", str(path)])
    cfg = Config(stt="fake:fixture", partial_every_s=600, stt_early="off")
    updates = []
    brain = SimpleNamespace(add_utterance=updates.append)

    async def run():
        try:
            return await cli._voice_start(args, cfg, None, brain, lambda _: None)
        finally:
            await brain._voice_task

    if subtype == PCM:
        assert asyncio.run(run()) == "open notes"
        engine.transcribe.assert_awaited_once_with(struct.pack("<h", 4000) * 1920, 16000)
        assert updates == ["open notes"]
    else:
        with pytest.raises(wave.Error):
            asyncio.run(run())
        engine.transcribe.assert_not_awaited()
        assert not updates


@pytest.mark.parametrize(
    "defect", ["float", "24-bit", "32-bit", "missing-guid", "other", "partial", "cut", "zero-rate"]
)
def test_invalid_audio_never_reaches_transcription(tmp_path, defect):
    path = tmp_path / "unsupported.wav"
    fmt = format_block(16000, 2)
    data = struct.pack("<hh", 3200, 4800) * 1920
    if defect == "float":
        fmt = format_block(16000, 2, bits=32, valid=32, subtype=FLOAT)
    elif defect in {"24-bit", "32-bit"}:
        width = int(defect[:2])
        fmt = format_block(16000, 2, bits=width, valid=width)
    elif defect == "missing-guid":
        fmt = fmt[:-2]
    elif defect == "other":
        fmt = format_block(16000, 2, subtype=bytes(16))
    elif defect == "partial":
        data += b"!"
    elif defect == "zero-rate":
        fmt = format_block(0, 2)
    blob = recording(fmt, data)
    if defect == "cut":
        blob = blob[: blob.index(b"data") + 8 + len(data) - 2]
    path.write_bytes(blob)
    engine = AsyncMock()
    pipeline = VoicePipeline(engine, None, partial_every_s=600)
    with pytest.raises((EOFError, wave.Error, ValueError)):
        asyncio.run(pipeline.run(wav_chunks(path, realtime=False)))
    engine.transcribe.assert_not_awaited()
    assert not pipeline.events


@pytest.mark.skipif(sys.version_info >= (3, 12), reason="newer Python owns the extensible header parser")
@pytest.mark.parametrize("settings", [{"extension": 20}, {"extension": 200}, {"valid": 17}, {"align": 2}])
def test_the_311_adapter_rejects_inconsistent_extensions(tmp_path, settings):
    path = tmp_path / "bad.wav"
    path.write_bytes(recording(format_block(16000, 2, **settings), bytes(4000)))
    with pytest.raises(wave.Error):
        read_wav(path)


def test_metadata_beyond_the_format_is_skipped_without_a_large_read(tmp_path, monkeypatch):
    path = tmp_path / "padded.wav"
    fmt = format_block(16000, 1) + bytes(65536)
    path.write_bytes(recording(fmt, b"\x00\x20" * 10))
    original = builtins.open
    requests = []

    def counted(name, *args, **kwargs):
        stream = original(name, *args, **kwargs)
        if str(name) == str(path):
            read = stream.read

            def bounded(n=-1):
                requests.append(n)
                return read(n)

            stream.read = bounded
        return stream

    monkeypatch.setattr(builtins, "open", counted)
    assert read_wav(path) == (b"\x00\x20" * 10, 16000)
    assert requests and all(0 <= n <= 40 for n in requests)
