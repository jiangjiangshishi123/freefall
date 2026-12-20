"""A silent FluidVoice response is final. A malformed one needs the full recording."""

import asyncio
from unittest.mock import AsyncMock, Mock

import httpx
import pytest

from freefall.audio import local_speech, stt
from freefall.audio.sources import resample
from freefall.config import Config
from freefall.server.session import Session


@pytest.mark.parametrize(
    ("body", "expected"),
    [
        pytest.param({"text": ""}, None, id="empty"),
        pytest.param({"text": " \t\n "}, None, id="whitespace"),
        pytest.param({"text": "  read the list  "}, "read the list", id="speech"),
        pytest.param({}, "local fallback", id="missing"),
        pytest.param({"text": None}, "local fallback", id="null"),
        pytest.param({"text": False}, "local fallback", id="false"),
        pytest.param({"text": True}, "local fallback", id="true"),
        pytest.param({"text": 0}, "local fallback", id="zero"),
        pytest.param({"text": 1}, "local fallback", id="number"),
        pytest.param({"text": []}, "local fallback", id="empty-array"),
        pytest.param({"text": {}}, "local fallback", id="empty-object"),
        pytest.param({"text": ["read the list"]}, "local fallback", id="array"),
        pytest.param({"text": {"value": "read the list"}}, "local fallback", id="object"),
    ],
)
def test_fluidvoice_distinguishes_silence_from_malformed_http_200(monkeypatch, body, expected):
    # Use a distinct tail so a truncated fallback cannot pass.
    pcm = b"\x00\x10\x00\xf0" * 6000 + b"\x00\x08\x00\xf8" * 600
    # Build the response outside the handler. A transport error can also trigger fallback.
    response = httpx.Response(200, json=body)
    respond = Mock(return_value=response)

    def client(self):
        return httpx.AsyncClient(transport=httpx.MockTransport(respond), trust_env=False)

    monkeypatch.setenv("FREEFALL_FLUIDVOICE_BASE_URL", "http://127.0.0.1:47733/v1")
    monkeypatch.setattr(stt.FluidVoiceTranscription, "_client", client)
    fallback = Mock(return_value="local fallback")
    downloaded = Mock(return_value="parakeet:v3")
    monkeypatch.setattr(local_speech, "downloaded", downloaded)
    monkeypatch.setattr(local_speech, "_run", fallback)

    async def run():
        session = Session(Config(provider="fake", decider="fake", stt="fluidvoice"))
        session.emit = AsyncMock()
        session.start = AsyncMock()
        try:
            await session.listen(pcm)
            if expected is None:
                session.start.assert_not_awaited()
                session.emit.assert_awaited_once_with("error", code="audio", message="No speech heard")
            else:
                session.start.assert_awaited_once_with(expected, user=True)
                session.emit.assert_not_awaited()
        finally:
            await session.close()

    asyncio.run(run())
    respond.assert_called_once()
    request = response.request
    assert request is respond.call_args.args[0]
    assert request.method == "POST"
    assert str(request.url) == "http://127.0.0.1:47733/v1/audio/transcriptions"
    assert stt.pcm_to_wav(resample(pcm, 24000, 16000), 16000) in request.content
    if expected == "local fallback":
        downloaded.assert_called_once_with(exclude="fluidvoice")
        fallback.assert_called_once_with("parakeet:v3", pcm, 24000, "")
    else:
        downloaded.assert_not_called()
        fallback.assert_not_called()
