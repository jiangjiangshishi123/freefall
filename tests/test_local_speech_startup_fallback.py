"""Automatic push-to-talk fallback may try loading another local model before sharing any PCM."""

import asyncio
import dataclasses
import hashlib
from types import SimpleNamespace
from unittest.mock import AsyncMock

import httpx
import pytest

from freefall.audio import local_speech, stt
from freefall.config import Config
from freefall.server.session import Session

FIRST = "parakeet:v3"
SECOND = "whisper:small"
THIRD = "whisper:turbo"
SPEECH = b"\x00\x10\x00\xf0" * 8000
PRIVATE = "/private/example/weights.onnx"


@pytest.fixture
def engines(monkeypatch, tmp_path):
    state = SimpleNamespace(loads=[], heard=[], broken={FIRST}, answer="open calendar")
    monkeypatch.setenv("FREEFALL_MODELS_DIR", str(tmp_path / "models"))
    monkeypatch.setattr(local_speech, "python_supported", lambda: True)
    monkeypatch.setattr(local_speech, "runtime_available", lambda: True)
    monkeypatch.setattr(local_speech, "_model", None)
    monkeypatch.setattr(local_speech, "install", lambda *a, **k: pytest.fail("unexpected model install"))
    monkeypatch.setattr(stt, "client", lambda *a, **k: pytest.fail("unexpected speech request"))
    monkeypatch.setattr(Config, "api_key", lambda *a: None)
    for spec in (FIRST, SECOND, THIRD):
        data = spec.encode()
        files = {"weights": ("weights", len(data), hashlib.sha256(data).hexdigest())}
        catalog = local_speech.MODELS
        monkeypatch.setitem(catalog, spec, dataclasses.replace(catalog[spec], files=files))
        folder = local_speech.model_dir(spec)
        folder.mkdir(parents=True)
        (folder / "weights").write_bytes(data)

    class Model:
        def __init__(self, spec):
            state.loads.append(spec)
            if spec in state.broken:
                raise RuntimeError(PRIVATE)
            self.spec = spec

        def transcribe(self, pcm, rate, language_hint):
            state.heard.append((self.spec, pcm, rate, language_hint))
            if isinstance(state.answer, Exception):
                raise state.answer
            return state.answer

    monkeypatch.setattr(local_speech, "Model", Model)
    return state


def config(**kwargs):
    return Config(provider="fake:demo", decider="local", stt_language="fr-CA", **kwargs)


async def listen(cfg):
    session = Session(cfg)
    session.start = AsyncMock()
    session.emit = AsyncMock()
    try:
        await session.listen(SPEECH)
        return session
    finally:
        await session.close()


@pytest.mark.parametrize("settings", [{}, {"stt": "off"}], ids=["missing-key", "kept-local"])
def test_a_model_that_cannot_start_does_not_hide_the_next_installed_model(engines, capsys, settings):
    cfg = config(**settings)
    selected = cfg.stt
    session = asyncio.run(listen(cfg))
    assert engines.loads == [FIRST, SECOND]
    assert engines.heard == [(SECOND, SPEECH, 24000, "fr")]
    session.start.assert_awaited_once_with("open calendar", user=True)
    assert cfg.stt == selected
    log = capsys.readouterr().err
    assert FIRST in log and SECOND in log and PRIVATE not in log


def test_one_failed_service_request_never_moves_to_another_service(engines, monkeypatch):
    requests = []

    def unavailable(request):
        requests.append(str(request.url))
        return httpx.Response(503, text="busy")

    async def run():
        async with httpx.AsyncClient(transport=httpx.MockTransport(unavailable)) as client:
            monkeypatch.setattr(stt, "client", lambda *a: client)
            monkeypatch.setattr(Config, "api_key", lambda *a: "fixture")
            return await listen(config(base_urls={"openai": "https://fixture.invalid/v1"}))

    session = asyncio.run(run())
    assert requests == ["https://fixture.invalid/v1/audio/transcriptions"]
    assert engines.heard == [(SECOND, SPEECH, 24000, "fr")]
    session.start.assert_awaited_once_with("open calendar", user=True)


@pytest.mark.parametrize("answer", ["", "[BLANK_AUDIO]", RuntimeError(PRIVATE)])
def test_an_engine_that_received_audio_is_not_retried_on_another_model(engines, answer, capsys):
    engines.broken.clear()
    engines.answer = answer
    session = asyncio.run(listen(config()))
    assert engines.loads == [FIRST] and engines.heard == [(FIRST, SPEECH, 24000, "fr")]
    session.start.assert_not_awaited()
    assert PRIVATE not in capsys.readouterr().err


def test_every_start_failed_reports_model_names_without_paths(engines, capsys):
    engines.broken.update((SECOND, THIRD))
    session = asyncio.run(listen(config()))
    assert engines.loads == [FIRST, SECOND, THIRD] and not engines.heard
    session.start.assert_not_awaited()
    err = session.emit.await_args.kwargs
    assert err["code"] == "audio" and err["speech_fallback"] is True and len(err["message"]) <= 40
    assert all(name in session.last_error for name in engines.broken)
    assert "MissingSTTKey" in session.last_error
    assert PRIVATE not in session.last_error + str(err) + capsys.readouterr().err


def test_the_only_failed_start_fits_in_the_overlay(engines):
    for spec in (SECOND, THIRD):
        (local_speech.model_dir(spec) / "weights").unlink()
    session = asyncio.run(listen(config()))
    assert engines.loads == [FIRST] and not engines.heard
    err = session.emit.await_args.kwargs
    assert err["speech_fallback"] is True and FIRST in err["message"] and len(err["message"]) <= 40


def test_explicit_service_keeps_the_original_error_when_its_one_fallback_fails(engines):
    session = asyncio.run(listen(config(named=frozenset({"stt"}))))
    assert engines.loads == [FIRST] and not engines.heard
    err = session.emit.await_args.kwargs
    assert "OpenAI" in err["message"] and err["speech_fallback"] is True


def test_explicit_stt_keeps_the_existing_single_fallback(engines):
    cfg = config(stt=THIRD, named=frozenset({"stt"}))
    engines.broken.add(THIRD)
    session = asyncio.run(listen(cfg))
    assert engines.loads == [THIRD, FIRST] and not engines.heard
    session.start.assert_not_awaited()
    assert cfg.stt == THIRD


def test_an_explicit_working_model_always_wins(engines):
    cfg = config(stt=THIRD, named=frozenset({"stt"}))
    session = asyncio.run(listen(cfg))
    assert engines.loads == [THIRD] and engines.heard == [(THIRD, SPEECH, 24000, "fr")]
    session.start.assert_awaited_once_with("open calendar", user=True)


def test_cancel_during_local_startup_cannot_advance_or_submit_the_recording(engines, monkeypatch):
    async def run():
        entered = asyncio.Event()

        async def warm(self):
            assert self.name == FIRST
            entered.set()
            await asyncio.Future()

        monkeypatch.setattr(local_speech.LocalTranscription, "warm", warm)
        task = asyncio.create_task(listen(config()))
        async with asyncio.timeout(5):
            await entered.wait()
            task.cancel()
            with pytest.raises(asyncio.CancelledError):
                await task

    asyncio.run(run())
    assert not engines.heard and not engines.loads
