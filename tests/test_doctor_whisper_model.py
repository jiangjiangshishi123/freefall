"""Read the existing local speech model list without sending audio or trusting aliases."""

import asyncio
import sys
from types import SimpleNamespace
from unittest.mock import AsyncMock

import httpx
import pytest

from freefall import cli
from freefall.audio import stt
from freefall.config import Config

BASE = "http://127.0.0.1:8766/reverse/speech/v1"
SMALL = "Systran/faster-whisper-small"
ENGLISH = SMALL + ".en"
OTHER = "another-private-model-name"


def inventory(*ids):
    return {"object": "list", "data": [{"object": "model", "id": name} for name in ids]}


@pytest.fixture
def server(monkeypatch):
    state = SimpleNamespace(
        responses=[httpx.Response(200, json=inventory(SMALL, OTHER))], requests=[], accepted={SMALL}
    )
    client = httpx.AsyncClient

    def handle(request):
        state.requests.append(request)
        if request.method == "GET":
            return state.responses.pop(0)
        assert request.method == "POST" and request.url.path.endswith("/audio/transcriptions")
        if any(b"\r\n\r\n" + name.encode() + b"\r\n" in request.content for name in state.accepted):
            return httpx.Response(200, json={"text": "fixture words"})
        return httpx.Response(404, json={"error": "unavailable"})

    def transport(**kwargs):
        assert not kwargs["trust_env"] and not kwargs["follow_redirects"]
        return client(transport=httpx.MockTransport(handle), **kwargs)

    monkeypatch.setattr(httpx, "AsyncClient", transport)
    monkeypatch.setenv("FREEFALL_WHISPER_LOCAL_BASE_URL", BASE)
    return state


@pytest.mark.parametrize("base", [BASE, "http://[::1]:8321/tenant%2Fblue/v1/", "https://127.0.0.1:9443/v1/"])
@pytest.mark.parametrize("model", [ENGLISH, "systran/faster-whisper-small", "small:custom", SMALL])
def test_compare_the_exact_id_on_the_selected_speech_route(server, monkeypatch, base, model):
    monkeypatch.setenv("FREEFALL_WHISPER_LOCAL_BASE_URL", base)
    cfg = Config(stt=f"whisper-local:{model}", stt_language="es")
    line, fix = cli.voice_check(cfg)
    (probe,) = server.requests
    assert str(probe.url) == base.rstrip("/") + "/models"
    assert probe.method == "GET" and not probe.content and "authorization" not in probe.headers
    assert "Spanish" in line and "answers at" in line
    assert OTHER not in line + (fix or "")
    if model == SMALL:
        assert fix is None
    else:
        assert "not listed" in line
        assert fix and "alias" in fix and "--stt" in fix and "Whisper" in fix

    # The diagnostic is advisory. The ordinary request still uses the user's exact choice.
    backend = stt.make_stt(cfg.stt, cfg)
    assert backend.form()["model"] == model
    if model == SMALL:
        assert asyncio.run(backend.transcribe(bytes(3200), 16000)) == "fixture words"
    else:
        with pytest.raises(stt.LocalSpeechError, match="HTTP 404"):
            asyncio.run(backend.transcribe(bytes(3200), 16000))
    assert [r.method for r in server.requests] == ["GET", "POST"]
    assert str(server.requests[-1].url) == base.rstrip("/") + "/audio/transcriptions"


@pytest.mark.parametrize("spec", ["whisper-local", "whisper-local:", "whisper-local:whisper-1"])
def test_default_and_compatibility_alias_need_no_model_fix(server, spec):
    line, fix = cli.voice_check(Config(stt=spec))
    assert "not listed" not in line and fix is None
    assert [r.method for r in server.requests] == ["GET"]


def test_an_unlisted_server_alias_can_still_transcribe(server):
    server.accepted.add("my-local-alias")
    cfg = Config(stt="whisper-local:my-local-alias")
    line, fix = cli.voice_check(cfg)
    assert "not listed" in line and fix and "alias" in fix
    assert "not running" not in line and "unavailable" not in fix
    assert asyncio.run(stt.make_stt(cfg.stt, cfg).transcribe(bytes(3200), 16000)) == "fixture words"
    assert len(server.requests) == 2


@pytest.mark.parametrize(
    "response",
    [
        httpx.Response(200, text="fixture HTML"),
        httpx.Response(200, json=[]),
        httpx.Response(200, json={"data": None}),
        httpx.Response(200, json=inventory()),
        httpx.Response(200, json={"data": [{"id": OTHER}]}),
        httpx.Response(200, json={"object": "list", "data": [{"id": OTHER}, {}]}),
        httpx.Response(200, json={"object": "list", "data": [{"id": OTHER}, None]}),
        httpx.Response(200, json={"object": "list", "data": [{"id": 1}]}),
        httpx.Response(200, json={"object": "list", "data": [{"object": "response", "id": OTHER}]}),
        httpx.Response(200, json=inventory("   ")),
        httpx.Response(200, json=inventory(" some-model")),
        httpx.Response(200, json=dict(inventory(OTHER), total=True)),
        httpx.Response(200, json=dict(inventory(OTHER), object="error")),
        httpx.Response(200, json=dict(inventory(OTHER), error="private-error")),
        httpx.Response(200, json=dict(inventory(OTHER), has_more=True)),
        httpx.Response(200, json=dict(inventory(OTHER), next_page_token="private-token")),
        httpx.Response(200, json=dict(inventory(OTHER), next="private-url")),
        httpx.Response(200, json=dict(inventory(OTHER), total=5)),
        httpx.Response(200, json=dict(inventory(OTHER), offset=2)),
        httpx.Response(200, json=dict(inventory(OTHER), pagination={"next": "private-url"})),
        httpx.Response(200, json=inventory(OTHER), headers={"link": '<https://example.invalid/>; rel="next"'}),
        httpx.Response(200, json=inventory(OTHER), headers={"content-range": "items 0-0/8"}),
        httpx.Response(206, json=inventory(OTHER)),
    ],
)
def test_inconclusive_inventories_are_only_a_reachability_check(server, response):
    server.responses = [response]
    line, fix = cli.voice_check(Config(stt=f"whisper-local:{ENGLISH}"))
    assert "answers at" in line and "not listed" not in line and fix is None
    assert all(s not in line for s in (OTHER, "private-token", "private-url", "example.invalid", "fixture HTML"))
    assert [request.method for request in server.requests] == ["GET"]


def test_a_list_at_the_root_is_not_evidence_about_the_speech_route(server):
    server.responses.insert(0, httpx.Response(404))
    line, fix = cli.voice_check(Config(stt=f"whisper-local:{ENGLISH}"))
    assert "answers at" in line and fix is None
    assert [r.url.path for r in server.requests] == ["/reverse/speech/v1/models", "/"]


@pytest.mark.parametrize("suffix", ["?token=private-value", "#private-value"])
def test_a_suffix_in_a_query_or_fragment_is_not_a_model_list(server, monkeypatch, suffix):
    monkeypatch.setenv("FREEFALL_WHISPER_LOCAL_BASE_URL", BASE + suffix)
    line, fix = cli.voice_check(Config(stt=f"whisper-local:{ENGLISH}"))
    assert fix is None and "not listed" not in line and "private-value" not in line
    assert len(server.requests) == 1


def test_non_loopback_service_is_still_refused_without_a_request(server, monkeypatch):
    monkeypatch.setenv("FREEFALL_WHISPER_LOCAL_BASE_URL", "https://example.invalid/v1")
    line, fix = cli.voice_check(Config(stt=f"whisper-local:{ENGLISH}"))
    assert "REFUSED" in line and "not listed" not in line and fix
    assert server.requests == []


def test_redirect_does_not_reach_the_target_or_expose_it(server):
    server.responses = [httpx.Response(302, headers={"location": "https://private.invalid/secret"})]
    line, fix = cli.voice_check(Config(stt=f"whisper-local:{ENGLISH}"))
    assert "REFUSED" in line and fix and "private.invalid" not in line + fix
    assert [r.method for r in server.requests] == ["GET"]


def test_doctor_omits_all_good_for_an_unlisted_explicit_speech_id(server, monkeypatch, capsys):
    cfg = Config(provider="fake:demo", decider="local", stt=f"whisper-local:{ENGLISH}")
    monkeypatch.setattr(cli, "_config_from_args", lambda _: cfg)
    monkeypatch.setattr(Config, "api_key", lambda *_: None)
    monkeypatch.setattr(Config, "api_key_source", lambda *_: None)
    monkeypatch.setattr(cli, "_host_app", lambda: "fixture")
    monkeypatch.setattr(cli, "_perm_checks", lambda: [])
    monkeypatch.setattr(cli.app_status, "check", lambda: ([], [], False))
    monkeypatch.setitem(
        sys.modules,
        "freefall.capture.displays",
        SimpleNamespace(list_displays=lambda: [], cursor_position=lambda: (0, 0)),
    )
    monkeypatch.setattr(cli, "_local_servers", AsyncMock(return_value=[]))
    monkeypatch.setattr("freefall.datadir.report", lambda *_: [])
    monkeypatch.setattr(cli, "app_selection", lambda: (None, None))
    monkeypatch.setattr(cli, "_port_open", lambda *_: False)
    monkeypatch.setattr(cli, "pointer_check", lambda *_: ("off", None))
    monkeypatch.setattr(cli, "chatgpt_plan_check", lambda *_: ("off", None))
    monkeypatch.setattr(cli, "agent_accounts_check", lambda: [])
    monkeypatch.setattr(cli, "doctor_fixes", lambda *a, **kw: [])
    monkeypatch.setattr(cli, "terminal_permission_fixes", lambda *_: [])
    assert cli.main(["doctor", "--stt", cfg.stt]) == 0
    output = " ".join(capsys.readouterr().out.split())
    assert "All good" not in output and "not listed" in output and "alias" in output
    assert OTHER not in output
    assert [request.method for request in server.requests] == ["GET"]
