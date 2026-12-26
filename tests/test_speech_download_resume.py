"""A single stalled model download can finish without retaining on-disk progress."""

import hashlib
import signal
from dataclasses import replace
from types import SimpleNamespace

import httpx
import pytest

from freefall.audio import local_speech as speech
from freefall.cli import main

SPEC = "whisper:small"
BLOCK = 1024
NAME = "encoder_model_quantized.onnx"
DATA = b"a" * BLOCK + b"b" * BLOCK + b"tail"
ETAG = '"fixture-version"'
INITIAL = {"accept-ranges": "bytes", "etag": ETAG, "content-length": str(len(DATA))}
REST = {
    "etag": ETAG,
    "content-length": str(len(DATA) - BLOCK),
    "content-range": f"bytes {BLOCK}-{len(DATA) - 1}/{len(DATA)}",
}


class Stream(httpx.SyncByteStream):
    def __init__(self, body, error=None):
        self.body, self.error, self.closed = body, error, 0

    def __iter__(self):
        yield self.body
        if self.error:
            raise self.error

    def close(self):
        self.closed += 1


@pytest.fixture
def transfer(monkeypatch, tmp_path):
    model = speech.MODELS[SPEC]
    files = {NAME: (model.files[NAME][0], len(DATA), hashlib.sha256(DATA).hexdigest())}
    monkeypatch.setitem(speech.MODELS, SPEC, replace(model, files=files, older=("0" * 40,)))
    monkeypatch.setenv("FREEFALL_MODELS_DIR", str(tmp_path / "models"))
    monkeypatch.setenv("HF_HUB_OFFLINE", "0")
    monkeypatch.setattr(speech, "CHUNK", BLOCK)
    folder = speech.model_dir(SPEC)
    seen = SimpleNamespace(requests=[], steps=[], folder=folder, target=folder / NAME)
    first = Stream(DATA[:BLOCK], httpx.ReadTimeout("fixture interrupted"))
    tail = Stream(DATA[BLOCK:])
    seen.first, seen.tail = first, tail
    seen.responses = [
        httpx.Response(200, headers=INITIAL, stream=first),
        httpx.Response(206, headers=REST, stream=tail),
    ]

    def service(request):
        seen.requests.append(request)
        if len(seen.requests) > 1:
            assert first.closed == 1
        return seen.responses.pop(0)

    with httpx.Client(transport=httpx.MockTransport(service), trust_env=False) as http:
        seen.install = lambda: speech.install(SPEC, seen.steps.append, copies=[], http=http)
        yield seen
        assert not http.is_closed
        assert not list(folder.glob("*.part"))


def test_a_stall_resumes_only_the_missing_bytes_in_one_install(transfer):
    f = transfer
    assert f.install() == f.folder
    original, retry = f.requests
    assert original.url == retry.url
    assert original.method == retry.method == "GET"
    assert "range" not in original.headers and "if-range" not in original.headers
    assert retry.headers["range"] == f"bytes={BLOCK}-" and retry.headers["if-range"] == ETAG
    assert retry.headers["accept-encoding"] == "identity"
    assert f.target.read_bytes() == DATA and speech.installed(SPEC)
    assert f.first.closed == f.tail.closed == 1
    assert f.steps == [BLOCK / len(DATA), (BLOCK * 2) / len(DATA), 1.0]


def test_use_the_written_offset_not_the_partial_network_buffer(transfer):
    f = transfer
    f.first.body = DATA[: BLOCK + 17]
    f.install()
    assert f.requests[1].headers["range"] == f"bytes={BLOCK}-"
    assert f.target.read_bytes() == DATA


def test_a_bad_local_copy_does_not_report_completion_before_the_repair(transfer):
    f = transfer
    f.folder.mkdir(parents=True)
    f.target.write_bytes(b"!" * len(DATA))
    f.install()
    assert f.target.read_bytes() == DATA
    assert f.steps == [BLOCK / len(DATA), (2 * BLOCK) / len(DATA), 1.0]


def test_only_a_verified_local_copy_advances_progress(transfer):
    f = transfer
    f.folder.mkdir(parents=True)
    f.target.write_bytes(DATA)
    f.install()
    assert not f.requests and f.steps == [1.0]


@pytest.mark.parametrize("correct", [True, False])
def test_cli_progress_never_rounds_an_unverified_tail_to_complete(transfer, monkeypatch, capsys, correct):
    f = transfer
    if not correct:
        f.tail.body = b"!" * len(f.tail.body)
    monkeypatch.setattr(speech, "runtime_available", lambda: True)
    monkeypatch.setattr(speech, "python_supported", lambda: True)
    monkeypatch.setattr(speech, "other_copies", lambda: [])
    monkeypatch.setattr(speech, "ca_problem", lambda: None)
    monkeypatch.setattr(signal, "signal", lambda *_: None)
    client = httpx.Client(transport=httpx.MockTransport(lambda _: f.responses.pop(0)), trust_env=False)
    monkeypatch.setattr(httpx, "Client", lambda **kw: client)
    assert main(["speech-model", "install", SPEC]) == (0 if correct else 1)
    lines = capsys.readouterr().out.splitlines()
    assert lines.count("progress 1.00") == int(correct)
    assert "progress 0.99" in lines
    assert (lines[-1] == "ready") == correct
    assert client.is_closed and not f.responses


@pytest.mark.parametrize(
    "headers",
    [
        {"accept-ranges": "none"},
        {"etag": 'W/"weak"'},
        {"etag": "unquoted"},
        {"etag": '"a", "b"'},
        {"content-encoding": "gzip"},
        {"content-length": "1"},
        {"content-range": "bytes 0-4/5"},
    ],
)
def test_do_not_resume_without_a_complete_identity_representation(transfer, headers):
    f = transfer
    f.responses[0].headers.update(headers)
    with pytest.raises(speech.LocalSpeechError):
        f.install()
    assert len(f.requests) == 1 and not f.target.exists() and f.first.closed == 1


@pytest.mark.parametrize("header", ["etag", "accept-ranges", "content-length"])
def test_no_validator_or_length_means_the_original_failure(transfer, header):
    f = transfer
    del f.responses[0].headers[header]
    with pytest.raises(speech.LocalSpeechError, match="ReadTimeout"):
        f.install()
    assert len(f.requests) == 1 and not f.target.exists()


@pytest.mark.parametrize("status", [400, 401, 403, 429, 500, 503])
def test_an_http_error_is_not_a_midstream_timeout(transfer, status):
    f = transfer
    f.responses[0].status_code = status
    with pytest.raises(speech.LocalSpeechError):
        f.install()
    assert len(f.requests) == 1 and f.first.closed == 1 and not f.target.exists()


@pytest.mark.parametrize(
    "defect",
    [
        "ignored",
        "404",
        "416",
        "503",
        "missing-etag",
        "different",
        "weak",
        "no-range",
        "wrong-start",
        "wrong-end",
        "wrong-total",
        "wrong-length",
        "no-length",
        "encoded",
        "short",
        "extra",
        "wrong-bytes",
        "second-timeout",
    ],
)
def test_no_unverified_tail_can_replace_a_previous_file_or_cause_a_third_download(transfer, defect):
    f = transfer
    f.folder.mkdir(parents=True)
    f.target.write_bytes(b"old weights")
    retry = f.responses[1]
    if defect in {"ignored", "404", "416", "503"}:
        retry.status_code = 200 if defect == "ignored" else int(defect)
    elif defect in {"missing-etag", "no-range", "no-length"}:
        del retry.headers[{"missing-etag": "etag", "no-range": "content-range", "no-length": "content-length"}[defect]]
    elif defect in {"different", "weak"}:
        retry.headers["etag"] = '"other-version"' if defect == "different" else "W/" + ETAG
    elif defect in {"wrong-start", "wrong-end", "wrong-total"}:
        start, end, total = BLOCK, len(DATA) - 1, len(DATA)
        start += int(defect == "wrong-start")
        end -= int(defect == "wrong-end")
        total += int(defect == "wrong-total")
        retry.headers["content-range"] = f"bytes {start}-{end}/{total}"
    elif defect == "wrong-length":
        retry.headers["content-length"] = "5"
    elif defect == "encoded":
        retry.headers["content-encoding"] = "gzip"
    elif defect == "short":
        f.tail.body = f.tail.body[:-1]
    elif defect == "extra":
        f.tail.body += b"!"
    elif defect == "wrong-bytes":
        f.tail.body = b"x" * len(f.tail.body)
    elif defect == "second-timeout":
        f.tail.error = httpx.ReadTimeout("fixture interrupted again")
    with pytest.raises(speech.LocalSpeechError) as error:
        f.install()
    assert len(f.requests) == 2 and f.first.closed == f.tail.closed == 1
    assert f.target.read_bytes() == b"old weights"
    assert all(word not in str(error.value) for word in ("fixture", "other-version", "https://"))
    assert f.steps == sorted(f.steps) and f.steps[-1] < 1


@pytest.mark.parametrize("during_tail", [False, True])
def test_cancellation_drops_the_partial_without_resuming_again(transfer, during_tail):
    f = transfer
    if during_tail:
        f.tail.error = SystemExit(143)
    else:
        f.first.error = SystemExit(143)
    with pytest.raises(SystemExit) as cancelled:
        f.install()
    assert cancelled.value.code == 143
    assert len(f.requests) == 1 + int(during_tail)
    assert f.first.closed == 1 and f.tail.closed == int(during_tail)
    assert not f.target.exists()


@pytest.mark.parametrize("amount", [0, 17])
def test_no_bytes_written_means_nothing_to_resume(transfer, amount):
    f = transfer
    f.first.body = DATA[:amount]
    with pytest.raises(speech.LocalSpeechError, match="ReadTimeout"):
        f.install()
    assert len(f.requests) == 1 and not f.target.exists()


def test_an_uninterrupted_download_remains_one_get(transfer):
    f = transfer
    f.first.body = DATA
    f.first.error = None
    f.install()
    assert len(f.requests) == 1 and f.target.read_bytes() == DATA


def test_a_second_file_cannot_trigger_another_resume(transfer, monkeypatch):
    f = transfer
    model = speech.MODELS[SPEC]
    other = "other.onnx"
    files = {**model.files, other: (other, len(DATA), hashlib.sha256(DATA).hexdigest())}
    monkeypatch.setitem(speech.MODELS, SPEC, replace(model, files=files))
    stalled = Stream(DATA[:BLOCK], httpx.ReadTimeout("second transfer"))
    f.responses.append(httpx.Response(200, headers=INITIAL, stream=stalled))
    with pytest.raises(speech.LocalSpeechError, match="ReadTimeout"):
        f.install()
    assert [r.headers.get("range") for r in f.requests] == [None, f"bytes={BLOCK}-", None]
    assert f.steps == sorted(f.steps) and f.steps[-1] < 1.0
    assert f.target.read_bytes() == DATA and not (f.folder / other).exists()
    assert stalled.closed == 1 and not speech.installed(SPEC)


def test_redirected_download_resumes_from_the_same_pin_with_fresh_redirects(transfer):
    f = transfer
    model = speech.MODELS[SPEC]
    url = f"https://huggingface.co/{model.repo}/resolve/{model.revision}/{model.files[NAME][0]}"
    seen = []

    def handler(request):
        seen.append((str(request.url), request.headers.get("range")))
        if request.url.host == "huggingface.co":
            return httpx.Response(302, headers={"location": f"https://cdn.invalid/file/{len(seen)}"})
        return f.responses.pop(0)

    with httpx.Client(transport=httpx.MockTransport(handler), follow_redirects=True, trust_env=False) as http:
        speech.install(SPEC, f.steps.append, copies=[], http=http)
    resume = f"bytes={BLOCK}-"
    assert seen == [
        (url, None),
        ("https://cdn.invalid/file/1", None),
        (url, resume),
        ("https://cdn.invalid/file/3", resume),
    ]
    assert f.target.read_bytes() == DATA and f.first.closed == f.tail.closed == 1


def test_cancellation_from_progress_closes_the_open_range(transfer):
    f = transfer

    def cancel(progress):
        if progress > BLOCK / len(DATA):
            raise SystemExit(143)

    with httpx.Client(transport=httpx.MockTransport(lambda _: f.responses.pop(0)), trust_env=False) as http:
        with pytest.raises(SystemExit) as interrupted:
            speech.install(SPEC, cancel, copies=[], http=http)
    assert interrupted.value.code == 143 and f.first.closed == f.tail.closed == 1
    assert not f.target.exists()
