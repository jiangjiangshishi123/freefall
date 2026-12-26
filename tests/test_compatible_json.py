"""A self-hosted planner can require one JSON reply. All HTTP here uses MockTransport."""

import asyncio
import json
from contextlib import asynccontextmanager
from unittest.mock import patch

import httpx
import pytest

from freefall import cli, config
from freefall.decide import get_decider
from freefall.live.resolve import ProviderGrounder
from freefall.providers import _http, get_provider
from freefall.providers.base import Frame, Message, ProviderError
from freefall.server.session import Session
from test_brain import make


@pytest.fixture
def cfg(tmp_path, monkeypatch):
    for key in ("FREEFALL_PROVIDER", "FREEFALL_DECIDER", "FREEFALL_COMPATIBLE_RESPONSE", "OPENAI_COMPATIBLE_API_KEY"):
        monkeypatch.delenv(key, raising=False)
    path = tmp_path / "client.toml"
    path.write_text(
        'provider = "openai-compatible:fixture"\ndecider = "fake"\ncompatible_response = "json"\n'
        '[base_urls]\nopenai-compatible = "http://127.0.0.1:8000/v1"\n',
        encoding="utf-8",
    )
    return config.load_config(path, {"data_dir": str(tmp_path), "runs_dir": str(tmp_path / "runs")})


def planner(cfg, spec=None):
    session = Session(cfg, ws=object())
    try:
        return session.brain(provider=spec, planning=True).provider
    finally:
        session.tasks.close()


@asynccontextmanager
async def gateway(reply):
    requests = []

    def respond(request):
        requests.append(request)
        return reply(request)

    async with httpx.AsyncClient(transport=httpx.MockTransport(respond), trust_env=False) as client:
        with patch.object(_http, "client", return_value=client):
            yield requests


def completion(text='done "Q3 Report"\n', *, finish="stop", **fields):
    message = {"role": "assistant", "content": text, **fields}
    return dict(
        choices=[dict(index=0, message=message, finish_reason=finish)],
        usage=dict(prompt_tokens=42, completion_tokens=7),
    )


async def collect(provider):
    return [chunk async for chunk in provider.stream([Message("user", "read title")], images=[Frame(b"jpeg", 4, 2, 0)])]


def test_json_only_planner_finishes_one_offline_task_with_one_upload(cfg):
    def reply(request):
        if json.loads(request.content)["stream"]:
            return httpx.Response(400, json={"error": {"message": "streaming is not supported"}})
        return httpx.Response(200, json=completion())

    async def run():
        async with gateway(reply) as requests:
            brain, _, backend, _ = make("", dry_run=True)
            brain.provider = planner(cfg)
            result = await brain.run("Read the report title")
            assert len(requests) == 1
            assert result.status == "done" and result.summary == "Q3 Report", result.error
            assert not backend.posted
            request = requests[0]
            assert str(request.url) == "http://127.0.0.1:8000/v1/chat/completions"
            body = json.loads(request.content)
            assert body["stream"] is False and "stream_options" not in body
            assert body["model"] == "fixture" and b"data:image/" in request.content
            assert request.extensions["timeout"]["read"] == _http.LOCAL_TIMEOUT.read
            timing = brain.provider.timing
            assert (timing.input_tokens, timing.output_tokens) == (42, 7)
            assert timing.request_start <= timing.headers_at <= timing.first_token_at <= timing.done_at

    asyncio.run(run())


def test_ping_uses_the_same_explicit_transport(cfg):
    async def run():
        async with gateway(lambda _: httpx.Response(200, json=completion("ok"))) as requests:
            ok, message = await cli._ping(cfg.provider, cfg)
            assert ok, message
            assert len(requests) == 1 and json.loads(requests[0].content)["stream"] is False

    asyncio.run(run())


def test_default_stream_does_not_negotiate_or_resend_a_frame(cfg):
    cfg.compatible_response = "sse"

    async def run():
        async with gateway(lambda _: httpx.Response(200, json=completion())) as requests:
            with pytest.raises(ProviderError, match="no stream events"):
                await collect(planner(cfg))
            assert len(requests) == 1 and json.loads(requests[0].content)["stream"] is True

    asyncio.run(run())


def test_only_an_explicit_planner_instance_changes_transport(cfg):
    cfg.api_key = lambda vendor: None
    for p in (
        get_provider(cfg.provider, cfg),
        get_decider("structured:" + cfg.provider, cfg).provider,
        ProviderGrounder(cfg.provider, cfg).provider,
        planner(cfg, "lmstudio:test"),
        planner(cfg, "ollama:test"),
        planner(cfg, "vllm:test"),
        planner(cfg, "openrouter:test"),
        planner(cfg, "deepseek:test"),
        planner(cfg, "vercel:test"),
    ):
        body = p.payload([Message("user", "hello")], [], 16)
        assert body["stream"] is True and body["stream_options"] == {"include_usage": True}


def test_same_spec_in_one_session_still_streams_for_structured_decisions(cfg):
    cfg.decider = "structured:" + cfg.provider
    session = Session(cfg, ws=object())
    try:
        brain = session.brain(planning=True)
        assert brain.provider.payload([], [], 10)["stream"] is False
        assert brain.decider.provider.payload([], [], 10)["stream"] is True
    finally:
        session.tasks.close()


def test_untrusted_config_cannot_turn_on_json(monkeypatch, tmp_path):
    monkeypatch.delenv("FREEFALL_COMPATIBLE_RESPONSE", raising=False)
    monkeypatch.chdir(tmp_path)
    monkeypatch.setattr(config, "CONFIG_PATHS", [config.CWD_CONFIG])
    path = tmp_path / "freefall.toml"
    path.write_text('compatible_response = "json"\n', encoding="utf-8")
    assert config.load_config().compatible_response == "sse"
    assert config.load_config(path).compatible_response == "json"
    monkeypatch.setenv("FREEFALL_COMPATIBLE_RESPONSE", "invalid")
    with pytest.raises(config.ConfigError, match="compatible_response"):
        config.load_config(path)


def test_cli_dry_run_uses_the_configured_planner(cfg, monkeypatch, capsys):
    from test_voice_local import _fake_capture

    _fake_capture(monkeypatch)
    monkeypatch.setattr(cli, "load_config", lambda *_: cfg)
    bodies = []

    def reply(request):
        bodies.append(json.loads(request.content))
        return httpx.Response(200, json=completion())

    client = httpx.AsyncClient(transport=httpx.MockTransport(reply), trust_env=False)
    try:
        monkeypatch.setattr(_http, "client", lambda _: client)
        assert cli.main(["run", "--dry-run", "--no-tap", "--text", "Read the report title"]) == 0
        assert "Q3 Report" in capsys.readouterr().out
        assert len(bodies) == 1 and bodies[0]["stream"] is False
    finally:
        asyncio.run(client.aclose())


@pytest.mark.parametrize(
    "reply",
    [
        completion("  "),
        completion(None, reasoning_content="private"),
        completion(["private"]),
        completion("private", role="user"),
        completion("private", refusal="not allowed"),
        completion("private", tool_calls=[{}]),
        completion("private", function_call={}),
        completion("private", finish="content_filter"),
        completion("private", finish="tool_calls"),
        completion("private", finish=None),
        dict(choices=completion("private")["choices"] * 2),
        dict(choices=[dict(completion()["choices"][0], index=True)]),
        dict(choices=[dict(completion()["choices"][0], delta={"content": "private"})]),
        dict(choices=[None]),
        dict(error={"message": "private"}, **completion()),
        [],
    ],
)
def test_ambiguous_or_refused_json_never_yields_a_planner_line(cfg, reply):
    async def run():
        async with gateway(lambda _: httpx.Response(200, json=reply)) as requests:
            with pytest.raises(ProviderError) as error:
                await collect(planner(cfg))
            assert len(requests) == 1 and "private" not in str(error.value)

    asyncio.run(run())


def test_a_truncated_completion_cannot_act_even_on_its_complete_first_line(cfg):
    async def run():
        body = completion('click 10 20\ntype "unfin', finish="length")
        async with gateway(lambda _: httpx.Response(200, json=body)) as requests:
            brain, _, backend, _ = make("", dry_run=True)
            brain.provider = planner(cfg)
            result = await brain.run("Read the report")
            assert len(requests) == 1 and not backend.posted
            assert result.status == "error" and result.commands == 0
            assert brain.provider.timing.truncated and brain.provider.timing.output_tokens == 7

    asyncio.run(run())


@pytest.mark.parametrize(
    "mime, body",
    [
        ("text/html", json.dumps(completion()).encode()),
        ("text/event-stream", b"data: [DONE]\n\n"),
        ("application/json", b'{"choices":'),
        ("application/json", b'{"value":NaN,"choices":' + json.dumps(completion()["choices"]).encode() + b"}"),
        ("application/json", b'{"choices":[],"choices":' + json.dumps(completion()["choices"]).encode() + b"}"),
    ],
)
def test_json_mode_never_switches_formats_or_replays_a_request(cfg, mime, body):
    async def run():
        async with gateway(lambda _: httpx.Response(200, content=body, headers={"content-type": mime})) as requests:
            with pytest.raises(ProviderError):
                await collect(planner(cfg))
            assert len(requests) == 1

    asyncio.run(run())


def test_exact_limit_returns_only_the_visible_text_and_typed_usage(cfg):
    async def run():
        body = completion("visible", reasoning_content="private")
        body["usage"] = {"prompt_tokens": True, "completion_tokens": 0}
        raw = json.dumps(body).encode().ljust(1024 * 1024)
        async with gateway(
            lambda _: httpx.Response(200, headers={"content-type": "application/json; charset=utf-8"}, content=raw)
        ) as requests:
            provider = planner(cfg)
            assert await collect(provider) == ["visible"]
            assert (provider.timing.input_tokens, provider.timing.output_tokens) == (None, 0)
            assert len(requests) == 1

    asyncio.run(run())


def test_an_oversize_reply_stops_reading_and_closes_the_body(cfg):
    class Oversize(httpx.AsyncByteStream):
        closed = False

        async def __aiter__(self):
            yield b" " * (1024 * 1024)
            yield b"x"
            raise AssertionError("read beyond the response limit")

        async def aclose(self):
            self.closed = True

    async def run():
        stream = Oversize()
        async with gateway(
            lambda _: httpx.Response(200, headers={"content-type": "application/json"}, stream=stream)
        ) as requests:
            with pytest.raises(ProviderError, match="1 MiB"):
                await collect(planner(cfg))
            assert len(requests) == 1 and stream.closed

    asyncio.run(run())


def test_stopping_while_json_is_in_flight_closes_it_without_retry(cfg):
    class Blocked(httpx.AsyncByteStream):
        closed = False

        async def __aiter__(self):
            yield b'{"choices":['
            self.reading.set()
            await asyncio.Event().wait()

        async def aclose(self):
            self.closed = True

    async def run():
        stream = Blocked()
        stream.reading = asyncio.Event()
        async with gateway(
            lambda _: httpx.Response(200, headers={"content-type": "application/json"}, stream=stream)
        ) as requests:
            brain, _, backend, _ = make("", dry_run=True)
            brain.provider = planner(cfg)
            task = asyncio.create_task(brain.run("Read the report"))
            async with asyncio.timeout(10):
                await stream.reading.wait()
                brain.killswitch.trigger("user stop")
                result = await task
            assert result.status == "stopped" and not backend.posted
            assert len(requests) == 1 and stream.closed

    asyncio.run(run())


def test_json_mode_keeps_http_status_model_hint_and_retry_after(cfg):
    async def run():
        for code in (404, 429):
            async with gateway(
                lambda _, code=code: httpx.Response(
                    code, headers={"retry-after": "2"}, json={"error": {"message": "missing"}}
                )
            ) as requests:
                with pytest.raises(ProviderError) as error:
                    await collect(planner(cfg))
                assert error.value.status == code and error.value.retry_after == 2
                assert len(requests) == 1
                if code == 404:
                    assert "openai-compatible:fixture" in str(error.value)

    asyncio.run(run())
