"""First speech-model install from an explicitly selected, offline Hub cache."""

import hashlib
import os
import signal
from dataclasses import replace
from pathlib import Path
from unittest.mock import Mock

import httpx
import pytest

from freefall.audio import local_speech as speech
from freefall.cli import main

WHISPER = "whisper:small"


def contents(name):
    return f"tiny fixture for {name}".encode()


def snapshots(cache, model):
    return cache / ("models--" + model.repo.replace("/", "--")) / "snapshots"


def write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)


def populate(cache, model, rev=None):
    root = snapshots(cache, model) / (rev or model.revision)
    for name, (remote, _, _) in model.files.items():
        write(root / remote, contents(name))
    return root


@pytest.fixture
def cache(tmp_path, monkeypatch):
    # Retain the catalog's actual paths and revisions with tiny stand-ins for every file.
    for spec, model in speech.MODELS.items():
        files = {
            name: (remote, len(contents(name)), hashlib.sha256(contents(name)).hexdigest())
            for name, (remote, _, _) in model.files.items()
        }
        monkeypatch.setitem(speech.MODELS, spec, replace(model, files=files))
    root = tmp_path / "hub cache"
    monkeypatch.setenv("FREEFALL_MODELS_DIR", str(tmp_path / "models"))
    monkeypatch.setenv("HF_HUB_CACHE", str(root))
    monkeypatch.setenv("HF_HUB_OFFLINE", "1")
    monkeypatch.delenv("HF_HOME", raising=False)
    monkeypatch.setattr(speech, "other_copies", lambda: [])
    monkeypatch.setattr(speech, "python_supported", lambda: True)
    monkeypatch.setattr(speech, "runtime_available", lambda: True)
    monkeypatch.setattr(signal, "signal", lambda *_: None)
    return root


@pytest.fixture
def offline(cache, monkeypatch):
    def forbidden(*args, **kwargs):
        pytest.fail("offline install entered HTTP setup or transport")

    monkeypatch.setattr(httpx.Client, "__init__", forbidden)
    monkeypatch.setattr(httpx.Client, "send", forbidden)
    monkeypatch.setattr(speech, "ca_problem", forbidden)
    return cache


@pytest.mark.parametrize(
    "spec,flag",
    [("whisper:small", "1"), ("whisper:turbo", "On"), ("canary:180m-flash", "YES"), ("parakeet:v3", "true")],
)
def test_first_install_reuses_pinned_files_and_removal_preserves_the_cache(offline, monkeypatch, capsys, spec, flag):
    model = speech.MODELS[spec]
    root = populate(offline, model)
    monkeypatch.setenv("HF_HUB_OFFLINE", flag)
    assert main(["speech-model", "install", spec]) == 0
    out = capsys.readouterr().out.splitlines()
    assert out[-2:] == ["progress 1.00", "ready"]
    assert speech.installed(spec)
    for name, (remote, _, _) in model.files.items():
        target = speech.model_dir(spec) / name
        assert target.read_bytes() == contents(name)
        assert not target.samefile(root / remote)
    assert main(["speech-model", "remove", spec]) == 0
    assert not speech.installed(spec)
    for name, (remote, _, _) in model.files.items():
        assert (root / remote).read_bytes() == contents(name)


@pytest.mark.parametrize("defect", ["missing", "truncated", "same size", "unpinned"])
def test_no_network_fallback_or_partial_weights_on_cache_miss(offline, capsys, defect):
    model = speech.MODELS[WHISPER]
    root = populate(offline, model)
    name = "encoder_model_quantized.onnx"
    remote = model.files[name][0]
    bad = root / remote
    if defect == "same size":
        bad.write_bytes(b"!" * len(contents(name)))
    elif defect == "truncated":
        bad.write_bytes(b"short")
    else:
        bad.unlink()
        if defect == "unpinned":
            populate(offline, model, "f" * 40)
            write(root.parent.parent / "refs/main", b"f" * 40)

    assert main(["speech-model", "install", WHISPER]) == 1
    last = capsys.readouterr().out.splitlines()[-1]
    assert last.startswith("error ") and "HF_HUB_OFFLINE" in last and remote in last
    assert "HF_HUB_CACHE" in last and str(offline) not in last
    assert not speech.installed(WHISPER)
    folder = speech.model_dir(WHISPER)
    assert not (folder / name).exists() and not list(folder.glob("*.part"))


def test_no_implicit_cache_or_download_through_a_supplied_client(offline, monkeypatch):
    monkeypatch.delenv("HF_HUB_CACHE")
    monkeypatch.setenv("XDG_CACHE_HOME", str(offline))
    populate(offline / "huggingface/hub", speech.MODELS[WHISPER])
    http = Mock()
    http.stream.side_effect = AssertionError("offline install asked the caller's client to download")
    with pytest.raises(speech.LocalSpeechError, match="HF_HUB_OFFLINE"):
        speech.install(WHISPER, http=http)
    assert not http.mock_calls


def test_offline_without_a_hub_cache_still_accepts_local_copies(offline, monkeypatch):
    monkeypatch.delenv("HF_HUB_CACHE")
    model = speech.MODELS[WHISPER]
    for name, (remote, _, _) in model.files.items():
        write(offline / model.folder / remote, contents(name))
    speech.install(WHISPER, copies=iter([offline]))
    assert speech.installed(WHISPER)


def test_cache_overrides_home_and_home_works_alone(offline, monkeypatch):
    home = offline.parent / "HF home"
    populate(home / "hub", speech.MODELS[WHISPER])
    monkeypatch.setenv("HF_HOME", str(home))
    with pytest.raises(speech.LocalSpeechError, match="HF_HUB_OFFLINE"):
        speech.install(WHISPER)
    monkeypatch.delenv("HF_HUB_CACHE")
    assert speech.install(WHISPER) == speech.model_dir(WHISPER)


def test_nested_hub_symlink_resolves_to_a_blob_without_linking_the_install(offline):
    model = speech.MODELS[WHISPER]
    root = populate(offline, model)
    name = "encoder_model_quantized.onnx"
    link = root / model.files[name][0]
    blob = root.parent.parent / "blobs" / model.files[name][2]
    write(blob, link.read_bytes())
    link.unlink()
    try:
        link.symlink_to(os.path.relpath(blob, link.parent))
    except OSError:
        if os.name == "nt":
            pytest.skip("this Windows host does not allow symlinks")
        raise
    installed = speech.install(WHISPER) / name
    assert not installed.is_symlink() and not installed.samefile(blob)
    blob.unlink()
    assert installed.read_bytes() == contents(name)


def test_sources_are_tried_in_order_for_each_file(offline, monkeypatch):
    spec = "parakeet:v3"
    model = speech.MODELS[spec]
    current = populate(offline, model)
    older = populate(offline, model, model.older[-1])
    folder = speech.model_dir(spec)
    handy = offline.parent / "Handy"
    monkeypatch.setattr(speech, "other_copies", lambda: [handy])
    first, second, third, fourth = model.files
    write(folder / first, contents(first))
    write(handy / model.folder / first, contents(first))
    write(handy / model.folder / second, contents(second))
    write(current / fourth, b"x" * len(contents(fourth)))
    opened = []
    original = Path.open

    def record(path, *args, **kwargs):
        if path.is_relative_to(offline.parent):
            opened.append(path)
        return original(path, *args, **kwargs)

    monkeypatch.setattr(Path, "open", record)
    speech.install(spec)
    assert opened == [folder / first, handy / model.folder / second, current / third, current / fourth, older / fourth]
    assert speech.installed(spec)


@pytest.mark.parametrize("flag", ["", "0", "off", "false", "other"])
def test_regular_download_ignores_hub_cache(cache, monkeypatch, flag):
    model = speech.MODELS[WHISPER]
    populate(cache, model)
    monkeypatch.setenv("HF_HUB_OFFLINE", flag)
    requested = []

    def download(request):
        requested.append(request.url.path)
        return httpx.Response(200, content=contents(request.url.path.rsplit("/", 1)[1]))

    with httpx.Client(transport=httpx.MockTransport(download)) as http:
        speech.install(WHISPER, http=http)
    assert requested == [f"/{model.repo}/resolve/{model.revision}/{remote}" for remote, _, _ in model.files.values()]
    assert speech.installed(WHISPER)
