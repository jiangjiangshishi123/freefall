"""Conservative free-space checks for the local speech installer, with tiny files only."""

import errno
import hashlib
import os
import signal
from contextlib import contextmanager
from dataclasses import replace
from types import SimpleNamespace
from unittest.mock import Mock

import httpx
import pytest

from freefall.audio import local_speech as speech
from freefall.cli import main

SPEC = "whisper:small"
CONFIG = "config.json"
WEIGHTS = "encoder_model_quantized.onnx"
DATA = {CONFIG: b"c" * 1024, WEIGHTS: b"w" * 4096}
TOTAL = sum(map(len, DATA.values()))


@pytest.fixture
def volume(tmp_path, monkeypatch):
    model = speech.MODELS[SPEC]
    files = {name: (model.files[name][0], len(data), hashlib.sha256(data).hexdigest()) for name, data in DATA.items()}
    monkeypatch.setitem(speech.MODELS, SPEC, replace(model, files=files))
    monkeypatch.setenv("FREEFALL_MODELS_DIR", str(tmp_path / "mounted volume" / "private-model-root"))
    monkeypatch.setenv("HF_HUB_OFFLINE", "0")
    monkeypatch.setattr(speech, "CHUNK", 1024)
    monkeypatch.setattr(speech, "runtime_available", lambda: True)
    monkeypatch.setattr(speech, "python_supported", lambda: True)
    monkeypatch.setattr(speech, "other_copies", lambda: [])
    monkeypatch.setattr(signal, "signal", lambda *_: None)

    folder = speech.model_dir(SPEC)
    state = SimpleNamespace(folder=folder, capacity=TOTAL, checks=[], stages=[], requests=[], bytes=0)
    real_fdopen = os.fdopen

    def occupied():
        return sum(p.stat().st_size for p in folder.iterdir())

    def usage(path):
        assert path == folder and folder.is_dir()
        free = state.capacity - occupied()
        state.checks.append(free)
        return SimpleNamespace(free=free)

    @contextmanager
    def limited(fd, mode):
        # Count existing files until their replacement is published.
        with real_fdopen(fd, mode) as f:

            def write(data):
                f.flush()
                peak = occupied() + len(data)
                state.stages.append(peak)
                if peak > state.capacity:
                    raise OSError(errno.ENOSPC, "No space left on device")
                return f.write(data)

            yield SimpleNamespace(write=write)

    def download(request):
        name = request.url.path.split("/")[-1]
        state.requests.append(name)
        state.bytes += len(DATA[name])
        return httpx.Response(200, content=DATA[name])

    monkeypatch.setattr(speech.shutil, "disk_usage", usage)
    monkeypatch.setattr(speech.os, "fdopen", limited)
    with httpx.Client(transport=httpx.MockTransport(download), trust_env=False) as client:
        state.install = lambda: speech.install(SPEC, copies=[], http=client)
        yield state
        assert not list(folder.glob("*.part"))


@pytest.mark.parametrize("free", [0, 1024, 3072, TOTAL - 1])
def test_fresh_install_checks_every_missing_file_before_the_first_request(volume, free):
    volume.capacity = free
    with pytest.raises(speech.LocalSpeechError) as error:
        volume.install()
    assert not volume.requests and not volume.stages
    message = str(error.value)
    assert SPEC in message and "free" in message.lower()
    assert all(f"{value:,}" in message for value in (TOTAL, free, TOTAL - free))
    assert "private-model-root" not in message
    assert not speech.installed(SPEC)


@pytest.mark.parametrize("spare", [0, 100])
def test_exact_fit_accepts_the_last_byte_on_the_selected_volume(volume, spare):
    volume.capacity = TOTAL + spare
    assert volume.install() == volume.folder
    assert volume.requests == [CONFIG, WEIGHTS]
    assert max(volume.stages) == TOTAL and speech.installed(SPEC)


def test_a_verified_first_file_leaves_only_the_missing_file_to_download(volume):
    volume.folder.mkdir(parents=True)
    (volume.folder / CONFIG).write_bytes(DATA[CONFIG])
    volume.install()
    assert volume.requests == [WEIGHTS] and volume.bytes == 4096
    assert max(volume.stages) == TOTAL and speech.installed(SPEC)


def test_complete_files_are_not_charged_again_by_the_preflight(volume):
    volume.folder.mkdir(parents=True)
    for name, data in DATA.items():
        (volume.folder / name).write_bytes(data)
    # Existing versions also stage valid files, one at a time. Leave room for the
    # largest individual copy but less than all the catalog files together.
    volume.capacity = TOTAL + len(DATA[WEIGHTS])
    volume.install()
    assert not volume.checks and not volume.requests and speech.installed(SPEC)


@pytest.mark.parametrize("free", [TOTAL - 1, TOTAL])
def test_a_copy_on_a_different_volume_still_needs_destination_space(volume, tmp_path, free):
    source = tmp_path / "other volume"
    model = speech.MODELS[SPEC]
    for name, content in DATA.items():
        path = source / model.folder / model.files[name][0]
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)
    volume.capacity = free
    client = Mock()
    if free < TOTAL:
        with pytest.raises(speech.LocalSpeechError):
            speech.install(SPEC, copies=[source], http=client)
        assert not volume.stages
    else:
        speech.install(SPEC, copies=[source], http=client)
        assert max(volume.stages) == TOTAL and speech.installed(SPEC)
    assert not client.mock_calls


def test_status_and_remove_do_not_require_free_space(volume, capsys):
    volume.folder.mkdir(parents=True)
    for name, data in DATA.items():
        (volume.folder / name).write_bytes(data)
    assert main(["speech-model", "status"]) == 0
    assert f"{SPEC} ready" in capsys.readouterr().out.splitlines()
    assert main(["speech-model", "remove", SPEC]) == 0
    assert capsys.readouterr().out.strip() == "missing"
    assert not volume.checks and not volume.requests


@pytest.mark.parametrize("old_size", [1, 4095, 8192])
def test_replacement_must_fit_while_the_old_weight_still_exists(volume, old_size):
    volume.folder.mkdir(parents=True)
    old = b"o" * old_size
    (volume.folder / CONFIG).write_bytes(DATA[CONFIG])
    (volume.folder / WEIGHTS).write_bytes(old)
    volume.capacity = 1024 + old_size + 4095
    with pytest.raises(speech.LocalSpeechError) as error:
        volume.install()
    assert not volume.requests and "4,096" in str(error.value)
    assert (volume.folder / WEIGHTS).read_bytes() == old
    volume.capacity += 1
    volume.install()
    assert volume.requests == [WEIGHTS] and (volume.folder / WEIGHTS).read_bytes() == DATA[WEIGHTS]
    assert max(volume.stages) == volume.capacity


def test_replacing_an_oversized_file_can_make_room_for_later_files(volume):
    volume.folder.mkdir(parents=True)
    (volume.folder / CONFIG).write_bytes(b"old data" * 1024)
    volume.capacity = 8192 + 1024
    volume.install()
    assert volume.requests == [CONFIG, WEIGHTS]
    assert max(volume.stages) == volume.capacity and speech.installed(SPEC)


def test_unrelated_partial_file_is_neither_deleted_nor_counted_as_reusable(volume):
    volume.folder.mkdir(parents=True)
    partial = volume.folder / (WEIGHTS + ".another.part")
    partial.write_bytes(b"other install")
    try:
        with pytest.raises(speech.LocalSpeechError):
            volume.install()
        assert not volume.requests and not volume.stages
        assert partial.read_bytes() == b"other install"
    finally:
        partial.unlink()


def test_no_http_client_or_certificate_setup_and_a_single_line_cli_error(volume, monkeypatch, capsys):
    volume.capacity = 3072
    client = Mock(side_effect=OSError("unexpected network setup"))
    monkeypatch.setattr(httpx, "Client", client)
    certificates = Mock(return_value=None)
    monkeypatch.setattr(speech, "ca_problem", certificates)
    assert main(["speech-model", "install", SPEC]) == 1
    client.assert_not_called()
    certificates.assert_not_called()
    lines = capsys.readouterr().out.splitlines()
    assert len(lines) == 1 and lines[0].startswith("error ") and "2,048" in lines[0]
    assert "private-model-root" not in lines[0]


def test_size_check_is_advisory_when_free_space_is_unknown(volume, monkeypatch):
    def unavailable(path):
        raise OSError("private volume information unavailable")

    monkeypatch.setattr(speech.shutil, "disk_usage", unavailable)
    volume.install()
    assert volume.requests == [CONFIG, WEIGHTS] and speech.installed(SPEC)


def test_space_lost_during_download_keeps_verified_files_and_cleans_the_current_part(volume):
    def download(request):
        name = request.url.path.rsplit("/", 1)[-1]
        if name == WEIGHTS:
            volume.capacity = 2048
        return httpx.Response(200, content=DATA[name])

    with httpx.Client(transport=httpx.MockTransport(download), trust_env=False) as client:
        with pytest.raises(speech.LocalSpeechError, match="Cannot save"):
            speech.install(SPEC, copies=[], http=client)
    assert (volume.folder / CONFIG).read_bytes() == DATA[CONFIG]
    assert not (volume.folder / WEIGHTS).exists()


def test_capacity_is_rechecked_after_an_earlier_file_is_published(volume, monkeypatch):
    replace_file = type(volume.folder).replace

    def replace_and_fill(path, target):
        result = replace_file(path, target)
        if target == volume.folder / CONFIG:
            volume.capacity = TOTAL - 1
        return result

    monkeypatch.setattr(type(volume.folder), "replace", replace_and_fill)
    with pytest.raises(speech.LocalSpeechError):
        volume.install()
    assert volume.requests == [CONFIG]
    assert (volume.folder / CONFIG).read_bytes() == DATA[CONFIG]
    assert not (volume.folder / WEIGHTS).exists()
