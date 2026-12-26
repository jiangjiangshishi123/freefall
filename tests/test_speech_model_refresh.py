"""A running brain must notice when an installed speech model is removed or replaced."""

import asyncio
import dataclasses
import hashlib
import os
import threading
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock

import httpx
import pytest

from freefall.audio import local_speech as speech
from freefall.config import Config
from freefall.server.session import Session

SPEC = "whisper:small"
PCM = b"\x00\x10\x00\xf0" * 8000
VOCAB = b"read title"


@pytest.fixture
def model(tmp_path, monkeypatch):
    state = SimpleNamespace(loads=0, heard=[], loading=None, listening=None, active=False)
    monkeypatch.setenv("FREEFALL_MODELS_DIR", str(tmp_path / "models"))
    monkeypatch.setattr(speech, "python_supported", lambda: True)
    monkeypatch.setattr(speech, "runtime_available", lambda: True)
    monkeypatch.setattr(speech, "_model", None)
    monkeypatch.setattr(httpx, "Client", lambda *a, **kw: pytest.fail("unexpected download"))
    catalog = speech.MODELS[SPEC]
    remote = tmp_path / "offline" / catalog.folder
    remote.mkdir(parents=True)
    files = {}
    for name, data in (("weights.onnx", b"tiny"), ("vocab.json", VOCAB)):
        (remote / name).write_bytes(data)
        files[name] = (name, len(data), hashlib.sha256(data).hexdigest())
    monkeypatch.setitem(speech.MODELS, SPEC, dataclasses.replace(catalog, files=files))
    state.install = lambda: speech.install(SPEC, copies=[remote.parent])
    state.vocab = state.install() / "vocab.json"

    class Model:
        def __init__(self, spec):
            assert not state.active
            self.spec = spec
            self.text = state.vocab.read_text(encoding="utf-8")
            state.loads += 1
            if state.loading:
                state.loading()

        def transcribe(self, pcm, rate, language_hint):
            assert not state.active
            state.active = True
            try:
                state.heard.append((state.loads, pcm, rate, language_hint))
                if state.listening:
                    state.listening()
                return self.text
            finally:
                state.active = False

    monkeypatch.setattr(speech, "Model", Model)
    return state


def test_removing_a_warm_model_stops_task_dispatch_until_reinstalled(model):
    async def run():
        cfg = Config(provider="fake", decider="local", stt=SPEC, stt_language="fr-CA")
        session = Session(cfg)
        session.emit, session.start = AsyncMock(), AsyncMock()
        try:
            await session.listen(PCM)
            session.start.assert_awaited_once_with("read title", user=True)
            session.start.reset_mock()
            speech.remove(SPEC)
            assert not speech.installed(SPEC)
            await session.listen(PCM)
            session.start.assert_not_awaited()
            assert len(model.heard) == 1
            assert session.emit.await_args.kwargs["speech_fallback"] is True
            assert f"speech-model install {SPEC}" in session.last_error
            model.install()
            await session.listen(PCM)
            session.start.assert_awaited_once_with("read title", user=True)
            assert model.heard == [(1, PCM, 24000, "fr"), (2, PCM, 24000, "fr")]
            assert cfg.stt == SPEC
        finally:
            await session.close()

    asyncio.run(run())


@pytest.mark.parametrize("change", ["in-place", "atomic", "repair"])
def test_a_replaced_file_reloads_once_before_the_next_request(model, change):
    speech._run(SPEC, None)
    path = model.vocab
    old = path.stat()
    if change == "in-place":
        path.write_bytes(VOCAB)
        os.utime(path, ns=(old.st_atime_ns, old.st_mtime_ns + 2_000_000_000))
    elif change == "atomic":
        replacement = path.with_suffix(".next")
        replacement.write_bytes(VOCAB)
        os.utime(replacement, ns=(old.st_atime_ns, old.st_mtime_ns))
        replacement.replace(path)
    else:
        path.write_bytes(b"edit title")
        model.install()
    assert path.read_bytes() == VOCAB and path.stat().st_size == old.st_size
    for _ in range(2):
        assert speech._run(SPEC, PCM, 24000, "fr") == "read title"
    assert model.loads == 2
    assert model.heard == [(2, PCM, 24000, "fr")] * 2


def test_unchanged_files_reuse_the_warm_model_without_reading_file_contents(model, monkeypatch):
    speech._run(SPEC, None)
    monkeypatch.setattr(Path, "open", lambda *_a, **_kw: pytest.fail("warm model reopened a file"))
    for language in ("fr", "es", "de"):
        assert speech._run(SPEC, PCM, 24000, language) == "read title"
    assert model.loads == 1
    assert [item[-1] for item in model.heard] == ["fr", "es", "de"]


def test_a_warm_recording_checks_metadata_outside_the_event_loop(model, monkeypatch):
    recognizer = speech.LocalTranscription(SPEC)
    asyncio.run(recognizer.warm())
    original = Path.stat
    workers = []

    def observe(path, *a, **kw):
        if path == model.vocab:
            workers.append(threading.get_ident())
        return original(path, *a, **kw)

    monkeypatch.setattr(Path, "stat", observe)
    assert asyncio.run(recognizer.transcribe(PCM, 24000)) == "read title"
    assert workers and threading.get_ident() not in workers
    assert model.loads == 1


@pytest.mark.parametrize("change", ["short", "directory"])
def test_invalid_weights_cannot_reuse_the_loaded_model(model, change):
    speech._run(SPEC, None)
    weights = model.vocab.with_name("weights.onnx")
    if change == "short":
        weights.write_bytes(b"x")
    else:
        weights.unlink()
        weights.mkdir()
    with pytest.raises(speech.LocalSpeechError, match="not downloaded"):
        speech._run(SPEC, PCM)
    assert not model.heard and model.loads == 1


def test_a_metadata_read_error_does_not_reuse_the_old_engine_or_disclose_paths(model, monkeypatch):
    speech._run(SPEC, None)
    original = Path.stat

    def unavailable(path, *args, **kwargs):
        if path == model.vocab:
            raise PermissionError("private model location")
        return original(path, *args, **kwargs)

    with monkeypatch.context() as blocked:
        blocked.setattr(Path, "stat", unavailable)
        with pytest.raises(speech.LocalSpeechError) as failure:
            speech._run(SPEC, PCM)
        assert not model.heard
        assert "private" not in str(failure.value) + failure.value.detail
    assert speech._run(SPEC, PCM) == "read title" and model.loads == 2


def test_a_file_disappearing_during_initialization_prevents_inference(model):
    model.loading = model.vocab.unlink
    with pytest.raises(speech.LocalSpeechError, match="changed"):
        speech._run(SPEC, PCM)
    assert not model.heard and speech._model is None
    model.loading = None
    model.install()
    assert speech._run(SPEC, PCM) == "read title" and model.loads == 2


def test_a_changed_preload_can_be_retried_without_an_unhandled_worker_error(model, monkeypatch):
    model.loading = model.vocab.unlink
    monkeypatch.setattr(speech.threading.Thread, "start", lambda worker: worker.run())
    speech.preload(SPEC)
    assert speech._model is None and not model.heard
    model.loading = None
    model.install()
    assert speech._run(SPEC, PCM) == "read title"


@pytest.mark.parametrize("stage", ["loading", "listening"])
@pytest.mark.parametrize("changed", [True, False])
def test_an_engine_error_is_preserved_unless_its_files_changed(model, stage, changed):
    def fail():
        if changed:
            model.vocab.unlink()
        raise RuntimeError("private engine path")

    setattr(model, stage, fail)
    if changed:
        with pytest.raises(speech.LocalSpeechError, match="changed") as failure:
            speech._run(SPEC, PCM)
        assert "private" not in failure.value.detail and speech._model is None
    else:
        with pytest.raises(RuntimeError, match="private engine path"):
            speech._run(SPEC, PCM)


def test_an_in_flight_result_from_a_removed_model_cannot_start_a_task(model):
    async def run():
        s = Session(Config(provider="fake", decider="local", stt=SPEC))
        s.emit, s.start = AsyncMock(), AsyncMock()
        model.listening = model.vocab.unlink
        try:
            await s.listen(PCM)
            s.start.assert_not_awaited()
            assert len(model.heard) == 1
            err = s.emit.await_args.kwargs
            assert err["speech_fallback"] is True and len(err["message"]) <= 40
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("cancel", [False, True])
def test_a_repair_waits_for_the_previous_worker_even_if_its_caller_was_cancelled(model, monkeypatch, cancel):
    async def run():
        loop = asyncio.get_running_loop()
        busy, queued = asyncio.Event(), asyncio.Event()
        release = threading.Event()
        second_pcm = PCM[:1024]
        original = speech._run

        def worker(*args):
            if args[1] == second_pcm:
                loop.call_soon_threadsafe(queued.set)
            return original(*args)

        def pause():
            if model.loads == 1:
                loop.call_soon_threadsafe(busy.set)
                assert release.wait(10)

        monkeypatch.setattr(speech, "_run", worker)
        model.listening = pause
        recognizer = speech.LocalTranscription(SPEC, "fr")
        first = asyncio.create_task(recognizer.transcribe(PCM, 24000))
        try:
            async with asyncio.timeout(5):
                await busy.wait()
                prior = speech._model
                model.vocab.write_bytes(b"edit title")
                model.install()
                if cancel:
                    first.cancel()
                    with pytest.raises(asyncio.CancelledError):
                        await first
                second = asyncio.create_task(recognizer.transcribe(second_pcm, 24000))
                await queued.wait()
                assert speech._model is prior and model.active and model.loads == 1
        finally:
            release.set()
        async with asyncio.timeout(5):
            if not cancel:
                with pytest.raises(speech.LocalSpeechError, match="changed"):
                    await first
            assert await second == "read title"
            assert speech._model is not prior and model.loads == 2
            assert model.heard == [(1, PCM, 24000, "fr"), (2, second_pcm, 24000, "fr")]

    asyncio.run(run())
