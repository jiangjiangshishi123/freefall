"""Reject empty MCP work before the bridge can open a local desktop session."""

import asyncio
from unittest.mock import AsyncMock, Mock

import pytest
from mcp.shared.memory import create_connected_server_and_client_session

from freefall.commands import MAX_ACT_LINES
from freefall.config import Config
from freefall.mcp import build
from freefall.server.session import Session

CASES = [
    ("freefall_run_task", {"text": ""}, "empty task"),
    ("freefall_run_task", {"text": "\n \t\u3000"}, "empty task"),
    ("freefall_act", {"lines": []}, "one command"),
    ("freefall_act", {"lines": ["  "]}, "line 1"),
    ("freefall_act", {"lines": ['say "sample"', "\t"]}, "line 2"),
    ("freefall_act", {"lines": ['say "sample"\npress return']}, "line 1"),
    ("freefall_act", {"lines": ['say "sample"\r']}, "line 1"),
    ("freefall_act", {"lines": ['say "sample"'] * (MAX_ACT_LINES + 1)}, str(MAX_ACT_LINES)),
    ("freefall_decide", {"questions": []}, None),
]


@pytest.mark.parametrize(("tool", "args", "reason"), CASES)
def test_empty_or_malformed_work_never_reaches_the_bridge(tool, args, reason):
    async def run():
        bridge = AsyncMock()
        bridge.call.side_effect = AssertionError("unnecessary control request")
        async with create_connected_server_and_client_session(build(bridge)) as client:
            result = await client.call_tool(tool, args)
        bridge.call.assert_not_awaited()
        if reason is None:
            assert not result.isError and not result.content
        else:
            message = " ".join(part.text for part in result.content)
            assert result.isError and reason in message
            assert "sample" not in message and "Traceback" not in message

    asyncio.run(run())


def test_local_session_never_needs_a_frame_for_these_calls(monkeypatch):
    # Intercept even the request for a backend. The regression must be safe
    # to run on an older version that eagerly opens one.
    request = Mock(side_effect=ValueError("synthetic backend refused"))
    monkeypatch.setattr("freefall.capture.backends.make_backend", request)
    forbidden = Mock(side_effect=AssertionError("unexpected desktop access"))
    for name in (
        "capture.capturer.Capturer.start",
        "capture.displays.pick_display",
        "capture.displays.cursor_position",
        "act.backend.make_input_backend",
    ):
        monkeypatch.setattr(f"freefall.{name}", forbidden)

    async def run():
        session = Session(Config(provider="fake:scripted", decider="fake", stt="off"), ws=None)
        assert session.local and session.mode == "dry-run" and session.telemetry is None
        session.emit = AsyncMock()
        try:
            async with create_connected_server_and_client_session(build(session)) as client:
                for tool, args, _ in CASES:
                    await client.call_tool(tool, args)
                assert session.capture is None and session.ring.newest() is None
                assert session.tasks.list() == [] and session.job is None
        finally:
            if not session.closing:
                await session.close()
        print(f"backend requests for {len(CASES)} calls: {request.call_count}")
        forbidden.assert_not_called()
        request.assert_not_called()

    asyncio.run(run())


@pytest.mark.parametrize("http", [False, True])
def test_valid_calls_reach_the_same_bridge_in_order(http):
    async def run():
        bridge = AsyncMock()
        bridge.call.side_effect = [{"task_id": 9}, ["ok"] * MAX_ACT_LINES, [{"answer": "yes"}]]
        server = build(bridge, http=http)
        task = "Tasks:\n1. Read the label\n2. Explain the result"
        commands = ['say "hello"'] * MAX_ACT_LINES
        question = {"kind": "predicate", "name": "present", "instructions": "Is the label present?"}
        async with create_connected_server_and_client_session(server) as client:
            for name, args in (
                ("freefall_run_task", {"text": task, "mode": "dry-run"}),
                ("freefall_act", {"lines": commands}),
                ("freefall_decide", {"questions": [question]}),
            ):
                result = await client.call_tool(name, args)
                assert not result.isError
        start, act, decide = bridge.call.await_args_list
        assert start.args == ("run_task",) and start.kwargs["text"] == task and start.kwargs["mode"] == "dry-run"
        assert act.args == ("act",) and act.kwargs["lines"] == commands
        assert decide.args == ("decide",) and decide.kwargs["questions"][0]["name"] == "present"

    asyncio.run(run())
