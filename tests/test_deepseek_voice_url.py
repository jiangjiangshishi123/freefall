"""DeepSeek chat and push to talk share the configured base URL, including a terminal /v1."""

import asyncio
from unittest.mock import AsyncMock, Mock

import httpx
import pytest

from freefall.audio import local_speech, stt
from freefall.cli import serve_notes
from freefall.config import Config
from freefall.providers import _http, get_provider
from freefall.providers.base import Message
from freefall.server.session import Session

SPEECH = b"\x00\x10\x00\xf0" * 8000


@pytest.mark.parametrize(
    "suffix, chat",
    [("", "/chat/completions"), ("/v1", "/v1/chat/completions"), ("/v1/", "/v1/chat/completions")],
    ids=["default", "versioned", "trailing-slash"],
)
def test_deepseek_only_setup_can_use_chat_and_the_first_spoken_request(monkeypatch, suffix, chat):
    paths = []
    fallback = Mock(return_value=None)
    monkeypatch.setenv("FREEFALL_DEEPSEEK_BASE_URL", "https://api.deepseek.com" + suffix)
    monkeypatch.setattr(Config, "api_key", lambda _, vendor: "fixture" if vendor == "deepseek" else None)
    monkeypatch.setattr(Config, "api_key_source", lambda *_: "FIXTURE")
    monkeypatch.setattr(local_speech, "downloaded", fallback)

    def service(request):
        paths.append(request.url.path)
        if request.url.path == chat:
            return httpx.Response(
                200,
                headers={"content-type": "text/event-stream"},
                text='data: {"choices":[{"delta":{"content":"Ready"}}]}\n\ndata: [DONE]\n\n',
            )
        if request.url.path == "/v1/tools/asr":
            return httpx.Response(200, json={"text": "open calendar"})
        return httpx.Response(404, text="unexpected route in fixture")

    async def run():
        async with httpx.AsyncClient(transport=httpx.MockTransport(service), trust_env=False) as wire:
            monkeypatch.setattr(_http, "client", lambda *a, **k: wire)
            monkeypatch.setattr(stt, "client", lambda *a, **k: wire)
            cfg = Config(provider="deepseek:deepseek-flash", decider="local")
            serve_notes(cfg)
            assert cfg.stt == "deepseek:asr"
            planner = get_provider(cfg.provider, cfg)
            assert [piece async for piece in planner.stream([Message("user", "Ready?")])] == ["Ready"]
            s = Session(cfg)
            s.start, s.emit = AsyncMock(), AsyncMock()
            try:
                await s.listen(SPEECH)
                assert paths == [chat, "/v1/tools/asr"]
                s.start.assert_awaited_once_with("open calendar", user=True)
                fallback.assert_not_called()
            finally:
                await s.close()

    asyncio.run(run())


@pytest.mark.parametrize(
    "base, expected",
    [
        ("/proxy", "/proxy/v1/tools/asr"),
        ("/proxy/v1/", "/proxy/v1/tools/asr"),
        ("/proxy/v1/tenant", "/proxy/v1/tenant/v1/tools/asr"),
        ("/proxy/v10", "/proxy/v10/v1/tools/asr"),
        ("/proxy/model-v1", "/proxy/model-v1/v1/tools/asr"),
        ("/proxy/V1", "/proxy/V1/v1/tools/asr"),
        ("/tenant%2Fv1", "/tenant%2Fv1/v1/tools/asr"),
        ("/proxy?route=/v1", "/proxy/v1/tools/asr?route=/v1"),
        ("/proxy/v1?x=a%2Fb&x=1+2&y=", "/proxy/v1/tools/asr?x=a%2Fb&x=1+2&y="),
        ("/tenant%20A/v1/?route=blue#local", "/tenant%20A/v1/tools/asr?route=blue"),
    ],
)
def test_proxy_paths_and_query_parameters_survive(monkeypatch, base, expected):
    monkeypatch.delenv("FREEFALL_DEEPSEEK_BASE_URL", raising=False)
    monkeypatch.setattr(Config, "api_key", lambda *_: "fixture")
    cfg = Config(base_urls={"deepseek": "https://gateway.invalid:8443" + base})
    requests = []

    def service(request):
        requests.append(request)
        return httpx.Response(200, json={"text": " ouvrir le calendrier "})

    async def run():
        async with httpx.AsyncClient(transport=httpx.MockTransport(service), trust_env=False) as wire:
            monkeypatch.setattr(stt, "client", lambda _: wire)
            return await stt.make_stt("deepseek:asr", cfg).transcribe(SPEECH, 24000)

    assert asyncio.run(run()) == "ouvrir le calendrier"
    (request,) = requests
    assert (request.url.scheme, request.url.host, request.url.port) == ("https", "gateway.invalid", 8443)
    assert request.url.raw_path == expected.encode("ascii")
    assert request.headers["authorization"] == "Bearer fixture"
    assert request.method == "POST" and stt.pcm_to_wav(SPEECH, 24000) in request.content


@pytest.mark.parametrize("status", [404, 429])
def test_a_failed_request_is_never_sent_to_another_path(monkeypatch, status):
    requests = []

    def service(request):
        requests.append(request.url.path)
        return httpx.Response(status, json={"error": {"message": "unavailable"}})

    async def run():
        async with httpx.AsyncClient(transport=httpx.MockTransport(service), trust_env=False) as wire:
            monkeypatch.setattr(stt, "client", lambda _: wire)
            recognizer = stt.DeepSeekTranscription("fixture", "https://gateway.invalid/v1")
            with pytest.raises(RuntimeError, match=f"STT HTTP {status}"):
                await recognizer.transcribe(SPEECH, 24000)

    asyncio.run(run())
    assert requests == ["/v1/tools/asr"]


@pytest.mark.parametrize("base", ["http://gateway.invalid/v1", "https://user@gateway.invalid/v1"])
def test_the_existing_base_url_checks_run_before_any_upload(monkeypatch, base):
    monkeypatch.delenv("FREEFALL_ALLOW_CLEARTEXT_BASE_URL", raising=False)
    monkeypatch.setenv("FREEFALL_DEEPSEEK_BASE_URL", base)
    monkeypatch.setattr(Config, "api_key", lambda *_: "fixture")
    monkeypatch.setattr(stt, "client", lambda *_: pytest.fail("unexpected request"))
    with pytest.raises(ValueError, match="base URL"):
        stt.make_stt("deepseek:asr", Config())
