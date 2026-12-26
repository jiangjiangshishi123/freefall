"""An installed speech model can change without changing any file's size."""

import asyncio
import dataclasses
import hashlib
import threading
from pathlib import Path
from unittest.mock import AsyncMock, Mock

import httpx
import pytest

from freefall.audio import local_speech
from freefall.cli import main
from freefall.config import Config
from freefall.server.session import Session

SPEC = "whisper:small"


@pytest.fixture
def model(monkeypatch):
    # Tiny stand-ins for the two kinds of file. The downloaded weights have
    # a different name on disk from the path in the publisher's repository.
    data = {"weights.onnx": b"weights", "vocab.json": b"vocabulary"}
    files = {n: ("onnx/" + n, len(b), hashlib.sha256(b).hexdigest()) for n, b in data.items()}
    monkeypatch.setitem(local_speech.MODELS, SPEC, dataclasses.replace(local_speech.MODELS[SPEC], files=files))
    folder = local_speech.model_dir(SPEC)
    folder.mkdir(parents=True)
    for name, content in data.items():
        (folder / name).write_bytes(content)
    monkeypatch.setattr(httpx, "Client", lambda *a, **kw: pytest.fail("unexpected HTTP setup"))
    monkeypatch.setattr(local_speech, "python_supported", lambda: True)
    monkeypatch.setattr(local_speech, "runtime_available", lambda: True)
    monkeypatch.setattr(local_speech, "_model", None)
    engine = Mock(spec=local_speech.Model)
    engine.return_value.spec = SPEC
    engine.return_value.transcribe.return_value = "open mail"
    monkeypatch.setattr(local_speech, "Model", engine)
    return folder, engine


@pytest.mark.parametrize("name", ["weights.onnx", "vocab.json"])
def test_same_size_damage_cannot_start_a_spoken_task(model, name):
    folder, engine = model
    path = folder / name
    original = path.read_bytes()
    path.write_bytes(original[:-1] + b"!")
    assert local_speech.installed(SPEC)  # the fast size check still passes

    async def listen():
        session = Session(Config(stt=SPEC))
        session.start = AsyncMock()
        session.emit = AsyncMock()
        speech = b"\x00\x10\x00\xf0" * 8000
        try:
            await session.listen(speech)
            assert session.start.await_args_list == []
            engine.assert_not_called()
            error = session.emit.await_args.kwargs
            assert error["speech_fallback"] and len(error["message"]) <= 40
            assert name in session.last_error and f"speech-model install {SPEC}" in session.last_error

            path.write_bytes(original)
            await session.listen(speech)
            session.start.assert_awaited_once_with("open mail", user=True)
        finally:
            await session.close()

    asyncio.run(listen())


def test_verify_checks_the_files_without_runtime_or_repair(model, monkeypatch, capsys):
    folder, engine = model
    monkeypatch.setattr(local_speech, "runtime_available", lambda: pytest.fail("runtime probe"))
    assert main(["speech-model", "verify", SPEC]) == 0
    assert capsys.readouterr().out == f"verified {SPEC}\n"
    vocab = folder / "vocab.json"
    vocab.write_bytes(b"vocabular!")
    assert main(["speech-model", "verify", SPEC]) == 1
    out = capsys.readouterr().out
    assert "vocab.json" in out and "SHA-256" in out and f"speech-model install {SPEC}" in out
    assert str(folder) not in out and vocab.read_bytes() == b"vocabular!"
    engine.assert_not_called()


def test_verify_missing_model_does_not_create_a_folder(capsys):
    assert main(["speech-model", "verify", SPEC]) == 1
    assert "missing" in capsys.readouterr().out
    assert not local_speech.model_dir(SPEC).exists()


@pytest.mark.parametrize("kind,hint", [("directory", "regular file"), ("truncated", "expected 7 bytes, found 5")])
def test_verify_rejects_wrong_file_type_or_size(model, capsys, kind, hint):
    folder, _ = model
    path = folder / "weights.onnx"
    if kind == "directory":
        path.unlink()
        path.mkdir()
    else:
        path.write_bytes(b"short")
    assert main(["speech-model", "verify", SPEC]) == 1
    out = capsys.readouterr().out
    assert "weights.onnx" in out and hint in out


def test_verify_reports_read_failure_without_local_paths(model, monkeypatch, capsys):
    folder, _ = model
    original = Path.open

    def denied(path, *args, **kwargs):
        if path == folder / "vocab.json":
            raise PermissionError("private location")
        return original(path, *args, **kwargs)

    monkeypatch.setattr(Path, "open", denied)
    assert main(["speech-model", "verify", SPEC]) == 1
    out = capsys.readouterr().out
    assert "vocab.json" in out and "private" not in out


def test_failed_preload_neither_loads_the_engine_nor_raises_in_the_worker(model, monkeypatch):
    folder, engine = model
    (folder / "vocab.json").write_bytes(b"vocabular!")
    # Run the background job here so any unhandled exception fails this test.
    monkeypatch.setattr(local_speech.threading.Thread, "start", lambda worker: worker.run())
    local_speech.preload(SPEC)
    engine.assert_not_called()
    with pytest.raises(local_speech.LocalSpeechError, match="Reinstall"):
        local_speech._run(SPEC, bytes(6400))


@pytest.mark.parametrize("warm_first", [True, False])
def test_verify_runs_once_off_the_event_loop(model, monkeypatch, warm_first):
    _, engine = model
    verify = local_speech.verify
    workers = []

    def check(spec):
        workers.append(threading.get_ident())
        verify(spec)

    async def run():
        stt = local_speech.LocalTranscription(SPEC)
        if warm_first:
            await stt.warm()
        replies = await asyncio.gather(*(stt.transcribe(bytes(6400), 16000) for _ in range(2)))
        assert replies == ["open mail", "open mail"]
        assert len(workers) == 1 and workers[0] != threading.get_ident()

    monkeypatch.setattr(local_speech, "verify", check)
    asyncio.run(run())
    engine.assert_called_once_with(SPEC)
