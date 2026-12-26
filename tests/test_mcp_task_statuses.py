"""Polling a task list should not disclose the rest of the session."""

import asyncio
import json
from unittest.mock import AsyncMock, Mock

from mcp.shared.memory import create_connected_server_and_client_session

from freefall import mcp
from freefall.config import Config
from freefall.server.session import Session
from freefall.tasks.queue import MAX_ITEMS
from test_task_ids_across_sessions import control, hub


def test_sdk_gets_only_the_requested_outcomes_in_order():
    async def run():
        session = Session(Config())
        other = session.tasks.add("unrelated title")
        session.tasks.note_for(other.id, "unrelated note")
        tasks = [session.tasks.add("same private title") for _ in range(5)]
        for task in tasks[:3]:
            session.tasks.done(task.id)
            session.tasks.note_for(task.id, "private note")
        session.asked.add(tasks[1].id)
        session.stopped.add(tasks[2].id)
        session.tasks.activate(tasks[3].id)
        ids = [t.id for t in reversed(tasks)]
        try:
            async with create_connected_server_and_client_session(mcp.build(session)) as client:
                result = await client.call_tool("freefall_task_statuses", {"ids": ids})
                assert not result.isError, result.content
                rows = result.structuredContent["result"]
                assert [r["task_id"] for r in rows] == ids
                assert [(r["state"], r["outcome"]) for r in rows] == [
                    ("queued", None),
                    ("active", None),
                    ("stopped", "stopped"),
                    ("done", "needs_input"),
                    ("done", "completed"),
                ]
                assert all(set(r) == {"task_id", "state", "outcome"} for r in rows)
                assert "private" not in str(result) and "unrelated" not in str(result)
                single = await client.call_tool("freefall_task_status", {"id": ids[-1]})
                assert "private note" in str(single)
            assert session.capture is None
        finally:
            await session.close()

    asyncio.run(run())


def test_control_has_one_bounded_read_and_never_loads_titles_or_notes(monkeypatch):
    async def run():
        server = hub()
        session = Session(Config(), task_ids=server.task_ids)
        server.sessions.add(session)
        try:
            ids = [session.tasks.add("private").id for _ in range(MAX_ITEMS)]
            for method in ("notes", "get", "list"):
                monkeypatch.setattr(session.tasks, method, Mock(side_effect=AssertionError(method)))
            trace = []
            session.tasks.db.set_trace_callback(trace.append)
            rows = await control(server, op="task_statuses", ids=ids)
            assert [r["task_id"] for r in rows["value"]] == ids
            assert len(trace) == 1 and "title" not in trace[0] and "notes" not in trace[0]
            assert "error" in await control(server, op="task_statuses", ids=[ids[0], ids[-1] + 1])
            for bad in ([], True, None, "1", [True], ["1"], [1.0], [0], [-1], [2**53], [1, 1], [*ids, 1]):
                assert "error" in await control(server, op="task_statuses", ids=bad)
            assert len(trace) == 2  # only the valid lookup and the unknown-id lookup reached SQL
        finally:
            server.sessions.discard(session)
            await session.close()

    asyncio.run(run())


def test_sdk_rejects_invalid_ids_before_opening_a_control_connection():
    async def run():
        bridge = Mock(call=AsyncMock(return_value=[]), close=AsyncMock())
        async with create_connected_server_and_client_session(mcp.build(bridge)) as client:
            for ids in ([], [False], [1.0], ["1"], [0], [-1], [2**53], [2, 2], list(range(1, MAX_ITEMS + 2))):
                assert (await client.call_tool("freefall_task_statuses", {"ids": ids})).isError
            bridge.call.assert_not_awaited()
            assert not (await client.call_tool("freefall_task_statuses", {"ids": [1, 2]})).isError
            bridge.call.assert_awaited_once_with("task_statuses", ids=[1, 2])

    asyncio.run(run())


def test_status_query_does_not_replace_a_running_local_session(monkeypatch):
    async def run():
        bridge = mcp.Bridge()
        bridge.local = local = Mock(close=AsyncMock(), call=AsyncMock())
        reader = asyncio.StreamReader()
        writer = Mock(drain=AsyncMock())
        monkeypatch.setattr(mcp, "sys", Mock(platform="win32"))
        monkeypatch.setattr(bridge, "_open_windows", AsyncMock(return_value=(reader, writer, "fixture")))
        value = [{"task_id": 41, "state": "active", "outcome": None}]
        reader.feed_data(json.dumps({"value": value}).encode() + b"\n")
        assert await bridge.call("task_statuses", ids=[41]) == value
        assert bridge.local is local
        local.close.assert_not_awaited()
        local.call.assert_not_awaited()
        assert json.loads(writer.write.call_args.args[0]) == {"op": "task_statuses", "ids": [41], "token": "fixture"}
        writer.close.assert_called_once()
        await bridge.close()

    asyncio.run(run())


def test_a_single_poll_follows_run_task_ids_when_a_question_stops_the_list():
    from test_task_list import LIST, scripted

    async def run():
        session = Session(Config(provider="fake:scripted", decider="fake"), ws=AsyncMock())
        session.emit = AsyncMock()
        old = session.tasks.add("unrelated request")
        session.tasks.done(old.id)
        log = []
        scripted(session, ["done", "asked", "done"], log)
        try:
            async with create_connected_server_and_client_session(mcp.build(session)) as client:
                started = await client.call_tool("freefall_run_task", {"text": LIST})
                assert not started.isError, started.content
                ids = json.loads(started.content[0].text)["list"]
                if session.list_job is not None:
                    await session.list_job
                result = await client.call_tool("freefall_task_statuses", {"ids": ids})
                assert not result.isError, result.content
                assert result.structuredContent["result"] == [
                    {"task_id": ids[0], "state": "done", "outcome": "completed"},
                    {"task_id": ids[1], "state": "done", "outcome": "needs_input"},
                    {"task_id": ids[2], "state": "stopped", "outcome": "stopped"},
                ]
                assert len(log) == 2
                unknown = await client.call_tool("freefall_task_statuses", {"ids": [ids[0], ids[-1] + 1]})
                assert unknown.isError and "unknown task" in str(unknown.content)
                assert "unrelated request" not in str(unknown.content)
        finally:
            await session.close()

    asyncio.run(run())
