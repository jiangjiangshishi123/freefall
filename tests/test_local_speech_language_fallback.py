"""An automatic local fallback should use an installed model for the requested language."""

import asyncio
import hashlib
import sys
import threading
from dataclasses import replace
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import MagicMock

import httpx
import pytest

from freefall.audio import local_speech as speech
from freefall.audio import stt
from freefall.cli import serve_notes
from freefall.config import Config
from freefall.server.session import Session

PARAKEET = "parakeet:v3"
CANARY = "canary:180m-flash"
SMALL = "whisper:small"
TURBO = "whisper:turbo"
ALL = (PARAKEET, CANARY, SMALL, TURBO)
PCM = b"\x00\x10\x00\xf0" * 3000


@pytest.fixture
def engines(tmp_path, monkeypatch):
    seen = SimpleNamespace(loaded=[], calls=[], reply="fixture transcript")
    monkeypatch.setenv("FREEFALL_MODELS_DIR", str(tmp_path / "models"))
    monkeypatch.setenv("FREEFALL_SPEECH_LANGUAGE", "en")
    monkeypatch.setattr(speech, "runtime_available", lambda: True)
    monkeypatch.setattr(speech, "python_supported", lambda: True)
    monkeypatch.setattr(speech, "_model", None)
    monkeypatch.setattr(speech, "install", lambda *a, **kw: pytest.fail("unexpected model download"))
    monkeypatch.setattr(Config, "api_key", lambda *_: None)
    monkeypatch.setattr(stt, "client", lambda *_: pytest.fail("unexpected hosted transcription"))

    # Keep the actual model wrappers and record exactly which option reaches recognize().
    numpy = MagicMock()
    seen.decode = numpy.frombuffer
    numpy.frombuffer.return_value.astype.return_value.__truediv__.return_value.__len__.return_value = 6000
    samples = numpy.interp.return_value.astype.return_value
    samples.__len__.return_value = 4000
    monkeypatch.setitem(sys.modules, "numpy", numpy)
    monkeypatch.setitem(sys.modules, "onnxruntime", MagicMock())

    def load(kind, path, **options):
        spec = next(name for name in ALL if speech.model_dir(name) == Path(path))
        seen.loaded.append(spec)

        def recognize(wave, sample_rate, **kwargs):
            assert wave is samples and sample_rate == 16000
            seen.calls.append((spec, kwargs.get("language")))
            if isinstance(seen.reply, Exception):
                raise seen.reply
            return seen.reply

        return SimpleNamespace(recognize=recognize)

    monkeypatch.setitem(sys.modules, "onnx_asr", SimpleNamespace(load_model=load))

    def available(*specs):
        for spec in specs:
            data = spec.encode()
            files = {"weights": ("weights", len(data), hashlib.sha256(data).hexdigest())}
            monkeypatch.setitem(speech.MODELS, spec, replace(speech.MODELS[spec], files=files))
            directory = speech.model_dir(spec)
            directory.mkdir(parents=True)
            (directory / "weights").write_bytes(data)

    seen.available = available
    return seen


def config(language, service="off", *, explicit=False):
    named = frozenset({"stt_language", "stt"} if explicit else {"stt_language"})
    if service == "off" and not explicit:
        # Start with the real configured default and no key. The user did not explicitly select "off".
        cfg = Config(provider="fake:demo", decider="local", stt_language=language, named=named)
        serve_notes(cfg)
        assert cfg.stt == "off"
        return cfg
    return Config(provider="fake:demo", decider="fake", stt=service, stt_language=language, named=named)


async def listen(cfg):
    session = Session(cfg)
    try:
        return await session.transcribe(PCM)
    finally:
        await session.close()


@pytest.mark.parametrize(
    "hint,installed,expected,option",
    [
        ("zh-CN", (CANARY, SMALL), SMALL, None),
        ("ja_JP", (CANARY, TURBO), TURBO, None),
        ("zh-Hant", ALL, SMALL, None),
        ("ko-KR", ALL, SMALL, None),
        ("pt-BR", (CANARY, SMALL), SMALL, None),
        ("ar", ALL, SMALL, None),
        ("yue-HK", ALL, TURBO, None),
        ("yue", (SMALL, TURBO), TURBO, None),
        ("fr-CA", (CANARY, SMALL), CANARY, "fr"),
        ("es_MX", (CANARY, TURBO), CANARY, "es"),
        ("fr-CA", ALL, PARAKEET, None),
        ("pt-BR", ALL, PARAKEET, None),
        ("zz", ALL, PARAKEET, None),
        ("xx-YY", (CANARY, SMALL), CANARY, "en"),
        ("auto", (CANARY, SMALL), CANARY, "en"),
        ("detect", ALL, PARAKEET, None),
        ("", ALL, PARAKEET, None),
        ("zh", (PARAKEET, CANARY), PARAKEET, None),
        ("ja", (CANARY,), CANARY, "en"),
        ("zh", (TURBO,), TURBO, None),
    ],
)
def test_one_installed_recognizer_receives_the_audio(engines, hint, installed, expected, option):
    engines.available(*installed)
    cfg = config(hint)
    assert asyncio.run(listen(cfg)) == "fixture transcript"
    assert engines.calls == [(expected, option)]
    assert engines.loaded == [expected]
    assert engines.decode.call_count == 1 and engines.decode.call_args.args[0] == PCM
    assert (cfg.stt, cfg.stt_language) == ("off", hint)


@pytest.mark.parametrize("service", [CANARY, "openai:unavailable", "off"])
def test_an_explicit_service_keeps_its_previous_behavior(engines, service):
    engines.available(CANARY, SMALL)
    assert asyncio.run(listen(config("zh-CN", service, explicit=True))) == "fixture transcript"
    assert engines.calls == [(CANARY, "en")]


@pytest.mark.parametrize("status", [200, 503])
def test_the_configured_service_stays_first_and_is_never_retried(engines, monkeypatch, status):
    engines.available(CANARY, SMALL)
    cfg = config("ja-JP", "openai:fixture")
    monkeypatch.setenv("FREEFALL_OPENAI_BASE_URL", "https://speech.invalid/v1")
    monkeypatch.setattr(Config, "api_key", lambda *_: "fixture")
    sent = []

    def service(request):
        sent.append(str(request.url))
        return httpx.Response(status, json={"text": "service transcript"})

    async def run():
        async with httpx.AsyncClient(transport=httpx.MockTransport(service), trust_env=False) as client:
            monkeypatch.setattr(stt, "client", lambda *_: client)
            return await listen(cfg)

    assert asyncio.run(run()) == ("service transcript" if status == 200 else "fixture transcript")
    assert sent == ["https://speech.invalid/v1/audio/transcriptions"]
    assert engines.calls == ([] if status == 200 else [(SMALL, None)])


def test_missing_models_preserve_the_original_error(engines):
    with pytest.raises(stt.SpeechOff):
        asyncio.run(listen(config("ja")))
    assert engines.calls == engines.loaded == []


def test_a_local_transcription_failure_never_sends_audio_to_a_second_model(engines):
    engines.available(*ALL)
    engines.reply = RuntimeError("engine failed after receiving audio")
    with pytest.raises(stt.SpeechOff):
        asyncio.run(listen(config("zh-CN")))
    assert engines.calls == [(SMALL, None)]


def test_cancel_while_selecting_a_language_never_starts_the_recognizer(engines, monkeypatch):
    engines.available(CANARY, SMALL)
    started, release = threading.Event(), threading.Event()
    owner = threading.get_ident()
    original = speech.problem

    def blocked(spec):
        assert threading.get_ident() != owner, "a model readiness check blocked the event loop"
        started.set()
        assert release.wait(timeout=5)
        return original(spec)

    monkeypatch.setattr(speech, "problem", blocked)

    async def run():
        task = asyncio.create_task(listen(config("zh")))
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
    assert engines.loaded == engines.calls == []
