"""WAV uploads through the DeepSeek ASR adapter. No actual service or microphone."""

import array
import asyncio
import io
import math
import threading
import wave
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import httpx
import pytest

from freefall import audio, cli
from freefall.audio import stt
from freefall.config import Config
from freefall.decide import Answer

URL = "https://asr.invalid"
RATES = (8000, 16000, 22050, 24000, 32000, 44100, 48000)
LIMIT = 8 * 1024**2


def tone(rate, hz, count):
    return array.array("h", (int(12000 * math.sin(2 * math.pi * hz * i / rate)) for i in range(count))).tobytes()


def read(wav):
    with wave.open(io.BytesIO(wav)) as stream:
        assert stream.getsampwidth() == 2 and stream.getnchannels() == 1
        return stream.getframerate(), stream.readframes(stream.getnframes())


@pytest.fixture
def gateway(monkeypatch):
    uploads = []

    async def post(url, *, files, **kwargs):
        assert url == URL + "/v1/tools/asr"
        name, wav, mime = files["file"]
        assert name == "audio.wav" and mime == "audio/wav"
        uploads.append(wav)
        if read(wav)[0] not in RATES:
            return httpx.Response(400, json={"error": "unsupported sample rate"})
        if len(wav) > LIMIT:
            return httpx.Response(413, json={"error": "file too large"})
        return httpx.Response(200, json={"text": "ouvrir les notes"})

    monkeypatch.setattr(stt, "client", Mock(return_value=SimpleNamespace(post=post)))
    return uploads


def send(pcm, rate):
    return asyncio.run(stt.DeepSeekTranscription("fixture", URL).transcribe(pcm, rate))


@pytest.mark.parametrize("rate", [11025, 44100, 96000])
def test_voice_file_reaches_the_same_decider_once(tmp_path, monkeypatch, gateway, rate):
    path = tmp_path / "utterance.wav"
    audio.write_wav(path, tone(rate, 330, rate // 5), rate)
    args = cli.build_parser().parse_args(["run", "--voice-file", str(path), "--stt", "deepseek:asr"])
    cfg = Config(provider="fake:demo", decider="fake", stt=args.stt, base_urls={"deepseek": URL})
    monkeypatch.setattr(Config, "api_key", lambda *_: "fixture")
    brain = SimpleNamespace(add_utterance=Mock())
    decide = AsyncMock(return_value=[Answer("addressed_to_agent", "predicate", probability=1.0)])

    async def request():
        first = await cli._voice_start(args, cfg, SimpleNamespace(decide=decide), brain, lambda _: None)
        await brain._voice_task
        return first

    assert asyncio.run(request()) == "ouvrir les notes"
    brain.add_utterance.assert_called_once_with("ouvrir les notes")
    assert decide.await_count == len(gateway) == 1
    actual, pcm = read(gateway[0])
    assert actual in RATES and len(pcm) == 2 * (actual // 5)


@pytest.mark.parametrize("rate", RATES)
def test_supported_wav_is_unchanged(gateway, rate):
    pcm = tone(rate, 220, rate // 3)
    assert send(pcm, rate) == "ouvrir les notes"
    assert gateway == [stt.pcm_to_wav(pcm, rate)]


@pytest.mark.parametrize("delta", [-2, 0, 2])
def test_limit_counts_the_wav_header(gateway, delta):
    pcm = bytes(LIMIT - 44 + delta)
    send(pcm, 48000)
    (wav,) = gateway
    if delta <= 0:
        assert wav == stt.pcm_to_wav(pcm, 48000)
    else:
        hz, result = read(wav)
        assert len(wav) <= LIMIT and len(result) // 2 == len(pcm) // 2 * hz // 48000


def test_duration_is_checked_before_resampling(gateway):
    samples = 120 * 11025
    with pytest.raises(stt.AudioTooLong):
        send(bytes(2 * (samples + 1)), 11025)
    stt.client.assert_not_called()
    send(bytes(2 * samples), 11025)
    (wav,) = gateway
    hz, result = read(wav)
    assert len(result) == 120 * hz * 2


@pytest.mark.parametrize(
    "pcm,rate",
    [(b"!", 16000), (b"bad", 96000), (bytes(20), 0), (bytes(20), -1), (b"", 96000), (bytes(2), 96000)],
    ids=["odd", "odd-before-conversion", "zero-rate", "negative-rate", "empty", "too-short"],
)
def test_invalid_pcm_never_opens_a_client(gateway, pcm, rate):
    with pytest.raises(ValueError):
        send(pcm, rate)
    stt.client.assert_not_called()


@pytest.mark.parametrize("rate", [11025, 37800, 96000])
def test_converter_preserves_time_and_both_silent_ends(gateway, rate):
    silence = bytes((rate // 10) * 2)
    pcm = silence + tone(rate, 770, rate // 4 + 7) + silence
    send(pcm, rate)
    hz, result = read(gateway[0])
    assert len(result) // 2 == (len(pcm) // 2 * hz) // rate
    quiet = 2 * (hz // 12)
    assert result[:quiet] == result[-quiet:] == bytes(quiet)
    assert any(result[quiet:-quiet])


@pytest.mark.parametrize("source", [96000, 44101])
def test_high_tone_does_not_fold_into_the_speech_band(gateway, source):
    # Taking every sixth sample would turn the 15 kHz tone into another 1 kHz tone.
    def rms(hz):
        send(tone(source, hz, source // 10), source)
        rate, result = read(gateway[-1])
        assert rate == 16000
        samples = array.array("h", result)[10:-10]
        return math.sqrt(sum(v * v for v in samples) / len(samples))

    speech = rms(1000)
    assert 8000 < speech < 9000
    assert rms(15000) < speech * 0.01


def test_filtered_samples_saturate_without_changing_sign(gateway):
    send(array.array("h", [-32768] * 960 + [32767] * 960).tobytes(), 96000)
    _, result = read(gateway[0])
    samples = array.array("h", result)
    assert all(v == -32768 for v in samples[4:156])
    assert all(v == 32767 for v in samples[164:-4])


@pytest.mark.parametrize("rate", [11025, 96000])
def test_cancelling_preparation_blocks_http_handoff(gateway, monkeypatch, rate):
    started, release = threading.Event(), threading.Event()
    caller = threading.get_ident()
    wrap = stt.pcm_to_wav

    def prepare(pcm, rate):
        assert threading.get_ident() != caller, "conversion blocked the event loop"
        started.set()
        assert release.wait(timeout=5)
        return wrap(pcm, rate)

    monkeypatch.setattr(stt, "pcm_to_wav", prepare)

    async def run():
        pcm = bytes(2 * (rate // 10))
        task = asyncio.create_task(stt.DeepSeekTranscription("fixture", URL).transcribe(pcm, rate))
        try:
            await asyncio.sleep(0)
            if task.done():
                await task
            assert await asyncio.to_thread(started.wait, 3)
            task.cancel()
            with pytest.raises(asyncio.CancelledError):
                await task
        finally:
            release.set()

    asyncio.run(run())
    stt.client.assert_not_called()
    assert not gateway


def test_preparation_error_is_not_uploaded(gateway, monkeypatch):
    monkeypatch.setattr(stt, "pcm_to_wav", Mock(side_effect=ValueError("bad audio")))
    with pytest.raises(ValueError, match="bad audio"):
        send(bytes(22050), 11025)
    stt.client.assert_not_called()


def test_missing_key_is_checked_before_conversion(gateway, monkeypatch):
    convert = Mock(side_effect=AssertionError("unexpected conversion"))
    monkeypatch.setattr(stt, "pcm_to_wav", convert)
    with pytest.raises(stt.MissingSTTKey):
        asyncio.run(stt.DeepSeekTranscription(None, URL).transcribe(bytes(9600), 96000))
    stt.client.assert_not_called()


def test_service_error_after_conversion_is_not_retried(gateway):
    post = AsyncMock(return_value=httpx.Response(429, json={"error": "limit"}))
    stt.client.return_value.post = post
    with pytest.raises(RuntimeError, match="429"):
        send(bytes(9600), 96000)
    stt.client.assert_called_once_with(URL)
    assert post.await_count == 1
    assert read(post.await_args.kwargs["files"]["file"][1])[0] == 16000
