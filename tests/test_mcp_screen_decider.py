"""The in-process MCP tool must not turn a text heuristic into a screen observation."""

import asyncio
import json
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest
from mcp.shared.memory import create_connected_server_and_client_session

from freefall.cli import serve_notes
from freefall.config import Config
from freefall.decide.fake import FakeDecider
from freefall.mcp import build
from freefall.server.session import HEADER, Session
from freefall.types import Frame
from test_instant import NoNetwork
from test_server import frame

QUESTIONS = [
    dict(name="colour", kind="choice", instructions="Which colour fills the screen?", options=["black", "white"]),
    dict(name="white", kind="predicate", instructions="Is the screen white?"),
    dict(name="brightness", kind="score", instructions="Rate the brightness.", levels=5),
]


@pytest.fixture(autouse=True)
def offline(monkeypatch):
    net = NoNetwork(monkeypatch)
    yield
    assert not net.calls


def session(decider="local", *, colour="white", local=False, cfg=None):
    s = Session(cfg or Config(provider="fake", decider=decider, stt="fake:search"), ws=None if local else object())
    s.emit = AsyncMock()
    if local:
        s.capture = SimpleNamespace(stop=Mock())
    s.ring.push(Frame(frame(color=colour)[HEADER.size :], 128, 96, s.clock.now()))
    return s


def refusal(reply):
    assert reply.isError, reply.content
    message = " ".join(part.text for part in reply.content if getattr(part, "text", None))
    assert "freefall_observe" in message and "decider" in message and "screen" in message
    assert "private-marker" not in message and "Traceback" not in message
    assert not reply.structuredContent


@pytest.mark.parametrize("decider", ["local", "heuristic", "none"])
@pytest.mark.parametrize("colour", ["black", "white"])
def test_a_valid_screen_question_cannot_be_answered_from_the_order_of_options(decider, colour):
    async def run():
        s = session(decider, colour=colour)
        jpeg = s.ring.newest().b64()
        async with create_connected_server_and_client_session(build(s)) as client:
            for order in (["black", "white"], ["white", "black"]):
                qs = [dict(QUESTIONS[0], options=order), *QUESTIONS[1:]]
                refusal(await client.call_tool("freefall_decide", {"questions": qs}))
            # The caller can still ask explicitly for the frame itself.
            observation = await client.call_tool("freefall_observe", {})
            assert not observation.isError
            assert observation.content[1].data == jpeg
            assert s.status == "Listening" and not s.acted

    asyncio.run(run())


@pytest.mark.parametrize("q", QUESTIONS, ids=["choice", "predicate", "score"])
def test_missing_key_fallback_cannot_produce_a_visual_result(monkeypatch, q):
    monkeypatch.delenv("OPENAI_API_KEY", raising=False)

    async def run():
        s = session("openai:fixture", local=True)
        serve_notes(s.cfg)
        assert s.cfg.decider == "local"
        s.status = "Working"
        question = dict(q, name="private-marker", instructions="private-marker")
        async with create_connected_server_and_client_session(build(s)) as client:
            refusal(await client.call_tool("freefall_decide", {"questions": [question]}))
            assert s.status == "Working" and s.cfg.decider == "local"
            s.emit.assert_not_awaited()

    asyncio.run(run())


def test_a_first_local_query_fails_before_opening_a_desktop_or_constructing_a_model(monkeypatch):
    def forbidden(*a, **kw):
        pytest.fail("opened a backend for an unsupported screen question")

    monkeypatch.setattr("freefall.capture.backends.make_backend", forbidden)
    monkeypatch.setattr("freefall.capture.displays.pick_display", forbidden)
    monkeypatch.setattr("freefall.server.session.get_decider", forbidden)

    async def run():
        s = Session(Config(decider=" LOCAL:private-marker "))
        try:
            with pytest.raises(ValueError, match="freefall_observe") as exc:
                await s.call("decide", questions=QUESTIONS)
            assert "private-marker" not in str(exc.value)
            assert s.capture is None and s.status == "Listening"
        finally:
            await s.close()

    asyncio.run(run())


def test_empty_and_malformed_calls_keep_their_existing_answers():
    async def run():
        s = session(local=True)
        async with create_connected_server_and_client_session(build(s)) as client:
            empty = await client.call_tool("freefall_decide", {"questions": []})
            assert not empty.isError and not empty.content
            for bad in ({"name": "q"}, dict(QUESTIONS[2], levels=12)):
                result = await client.call_tool("freefall_decide", {"questions": [bad]})
                assert result.isError and "validation" in result.content[0].text.lower()
                assert "freefall_observe" not in result.content[0].text
            with pytest.raises(TypeError):
                await s.call("decide", questions=[{"name": "only"}])
            assert s.status == "Listening"

    asyncio.run(run())


def test_missing_held_and_stale_frames_keep_their_errors(monkeypatch):
    async def run():
        s = session(local=True)
        try:
            with monkeypatch.context() as patch:
                patch.setattr(s.ring, "wait_first", AsyncMock(return_value=None))
                with pytest.raises(ValueError, match="no screen frame"):
                    await s.call("decide", questions=QUESTIONS)
            s.note_frames_held("synthetic hold")
            with pytest.raises(ValueError, match="synthetic hold"):
                await s.call("decide", questions=QUESTIONS)
            s.note_frames_held(None)
            # The previous frame exists, but there is no fresh one yet.
            monkeypatch.setattr(s.ring, "wait_first", AsyncMock(return_value=s.ring.newest()))
            monkeypatch.setattr(s.ring, "wait_for", AsyncMock(return_value=False))
            with pytest.raises(ValueError, match="waiting for a fresh frame"):
                await s.call("decide", questions=QUESTIONS)
            assert s.status == "Listening"
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("local", [True, False])
def test_a_scripted_visual_route_still_receives_the_image(monkeypatch, local):
    decider = FakeDecider({"colour": "white", "white": 1, "brightness": 4})
    monkeypatch.setattr("freefall.server.session.get_decider", lambda *a: decider)

    async def run():
        s = session("fake", local=local)
        async with create_connected_server_and_client_session(build(s)) as client:
            result = await client.call_tool("freefall_decide", {"questions": QUESTIONS})
            assert not result.isError
            rows = [json.loads(part.text) for part in result.content]
            assert (rows[0]["choice"], rows[1]["probability"], rows[2]["score"]) == ("white", 1, 4)
            assert len(decider.calls) == 1 and decider.calls[0]["images"] == 1
            assert s.status == "Listening"

    asyncio.run(run())


def test_a_local_planner_does_not_make_the_offline_checker_see_images(monkeypatch, tmp_path):
    from freefall.config import load_config

    monkeypatch.delenv("FREEFALL_DECIDER", raising=False)
    monkeypatch.delenv("FREEFALL_PROVIDER", raising=False)
    config = tmp_path / "settings.toml"
    config.write_text('provider = "ollama:private-marker"\n', encoding="utf-8")
    cfg = load_config(config)
    assert cfg.decider == "local"

    async def run():
        s = session(cfg=cfg)
        async with create_connected_server_and_client_session(build(s)) as client:
            refusal(await client.call_tool("freefall_decide", {"questions": QUESTIONS}))

    asyncio.run(run())


def test_another_deciders_own_refusal_is_preserved():
    async def run():
        s = session("nemotron")
        async with create_connected_server_and_client_session(build(s)) as client:
            reply = await client.call_tool("freefall_decide", {"questions": QUESTIONS})
            assert reply.isError and "Nemotron Decision reads text only" in reply.content[0].text
            assert s.status == "Listening"

    asyncio.run(run())


def test_only_an_explicit_observation_starts_the_local_backend_after_a_refusal(monkeypatch):
    counts = []

    class FixtureCapture:
        def __init__(self, backend, display, clock, ring, **options):
            self.clock = clock
            self.ring = ring

        def start(self):
            counts.append("start")
            self.ring.push(Frame(frame()[HEADER.size :], 128, 96, self.clock.now()))
            return self

        def stop(self):
            counts.append("stop")

    monkeypatch.setattr("freefall.capture.backends.make_backend", lambda *_: object())
    monkeypatch.setattr("freefall.capture.displays.pick_display", lambda *_: object())
    monkeypatch.setattr("freefall.capture.capturer.Capturer", FixtureCapture)

    async def run():
        s = Session(Config(provider="fake", decider="local"))
        async with create_connected_server_and_client_session(build(s)) as client:
            refusal(await client.call_tool("freefall_decide", {"questions": QUESTIONS}))
            assert not counts
            observation = await client.call_tool("freefall_observe", {})
            assert not observation.isError and counts == ["start"]
            refusal(await client.call_tool("freefall_decide", {"questions": QUESTIONS}))
            assert counts == ["start"]
        assert counts == ["start", "stop"]

    asyncio.run(run())
