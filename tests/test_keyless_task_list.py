"""A first dry run before a planner key is available. Synthetic WebSocket
frames, the usual instant-command checks and no external service."""

import asyncio
from contextlib import asynccontextmanager
from unittest.mock import AsyncMock

import pytest

from brain_host import as_brain_host
from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server import Hub
from freefall.server.dispatch import MissingKey
from test_instant import NoNetwork
from test_server import ack, frame, send, until
from ws_test_server import socket_dir, ws_connection

SCROLLS = "1. scroll down\n2. scroll up"


@pytest.fixture
def offline(monkeypatch):
    monkeypatch.delenv("OPENAI_API_KEY", raising=False)
    net = NoNetwork(monkeypatch)
    yield
    assert not net.calls


@asynccontextmanager
async def preview(platform="linux"):
    with pytest.MonkeyPatch.context() as mp, socket_dir() as tmp:
        as_brain_host(mp, platform)
        hub = Hub(Config(provider="openai:fixture", decider="local", stt="fake:search"))
        async with ws_connection(hub.websocket, tmp + "/ws") as ws:
            await send(
                ws, "session.create", platform=platform, mode="dry-run", modes=["dry-run", "background", "guide"]
            )
            created = await until(ws, "session.created")
            if platform in ("windows", "linux"):
                assert created["missing_key_env"] == "OPENAI_API_KEY"
            await until(ws, "computer.label.updated", label="Listening")
            await ws.send(frame())
            await send(ws, "media.frame.meta", seq=17, display=7)
            s = next(iter(hub.sessions))
            await s.ring.wait_first()
            yield ws, s


async def command(ws, outcome="allow"):
    verdict = await until(ws, "computer.safety.finished")
    assert verdict["outcome"] == outcome
    [c] = (await until(ws, "computer.commands"))["cmds"]
    assert c["mode"] == "dry-run" and not c.get("confirmed")
    return c


@pytest.mark.parametrize("platform", ["linux", "windows"])
def test_independent_previews_reuse_each_announced_task_id(offline, platform):
    async def run():
        async with preview(platform) as (ws, s):
            first = await s.start("Tasks:\n- scroll down\n- zoom in\n- page up\n- press ctrl+w", user=True)
            ids = first["list"]
            assert len(set(ids)) == 4
            assert [t["state"] for t in await s.call("tasks")] == ["active", "queued", "queued", "queued"]
            lines = ["scroll 64 48 0 360", "press control+=", "scroll 64 48 0 -120", "press control+w"]
            for i, expected in enumerate(lines):
                # Closing the tab would still ask. A preview grants no approval.
                c = await command(ws, "confirm" if expected == "press control+w" else "allow")
                assert c["line"] == expected
                await ack(ws, c)
                end = await until(ws, "task.updated", state="done", task_id=ids[i])
                assert end["origin"] == "user" and end["notes"][-1].startswith("instant:")
                if expected == "press control+w":
                    assert "would ask user" in end["notes"][-1]
            await s.list_job
            assert [t["task_id"] for t in await s.call("tasks")] == ids
            assert not s.turn_busy()

    asyncio.run(run())


@pytest.mark.parametrize(
    "second",
    [
        "summarize the screen",
        "click",
        "again",
        "one more page",
        "type sample",
        "open Notes",
        "new tab",
        "run my routine",
        "press a",
        "press h e l l o",
        "press shift+a",
        "press ctrl+a+b",
        "press ctrl+shift",
        "scroll down 500",
    ],
)
def test_entire_list_is_rejected_before_adding_tasks(offline, second):
    async def run():
        async with preview() as (ws, s):
            s.last_scroll = (s.clock.now(), 0, -240)
            s.state["frontmost_app"] = "Chrome"
            await send(ws, "input.text.append", text="1. scroll down\n2. " + second + "\nkeep going if one fails")
            error = await until(ws, "error", code="missing_key")
            assert "sample" not in error["message"]
            assert not s.tasks.list() and s.job is None and s.list_job is None

    asyncio.run(run())


@pytest.mark.parametrize(
    "opts",
    [
        dict(user=False),
        dict(user=True, provider="openai:fixture"),
        dict(user=True, decider="local"),
        dict(user=True, mode="background"),
        dict(user=True, mode="guide"),
    ],
)
def test_no_mode_change_model_override_or_replayed_request(offline, opts):
    async def run():
        async with preview() as (_, s):
            with pytest.raises(MissingKey):
                await s.start(SCROLLS, **opts)
            assert s.mode == "dry-run" and not s.tasks.list()

    asyncio.run(run())


def test_old_platform_and_configured_planners_stay_on_the_planner_path(offline, monkeypatch):
    async def run():
        async with preview("macos") as (_, s):
            with pytest.raises(MissingKey):
                await s.start(SCROLLS, user=True)
            assert not s.tasks.list()
        async with preview() as (ws, s):
            monkeypatch.setenv("OPENAI_API_KEY", "fixture")
            monkeypatch.setattr(
                "freefall.server.session.get_provider", lambda *_: FakeProvider(script='done "planned"\n')
            )
            first = await s.start(SCROLLS, user=True)
            for tid in first["list"]:
                [c] = (await until(ws, "computer.commands"))["cmds"]
                assert c["line"] == 'done "planned"'
                await ack(ws, c)
                await until(ws, "task.updated", state="done", task_id=tid)
            await s.list_job

    asyncio.run(run())


@pytest.mark.parametrize("keep", [True, False])
def test_a_rejected_scroll_obeys_the_existing_list_policy(offline, keep):
    async def run():
        async with preview() as (ws, s):
            text = SCROLLS + ("\nkeep going if one fails" if keep else "")
            await s.start(text, user=True)
            await ack(ws, await command(ws), ok=False)
            # A stale_target refusal requires a fresh frame before the
            # ordinary instant command can finish. Never replay that scroll.
            await ws.send(frame(seq=18, color="black"))
            await send(ws, "media.frame.meta", seq=18, display=7)
            if keep:
                second = await command(ws)
                assert second["frame_seq"] == 18 and second["line"] == "scroll 64 48 0 -360"
                await ack(ws, second)
            await asyncio.wait_for(s.list_job, 3)
            assert [t["state"] for t in await s.call("tasks")] == ["stopped", "done" if keep else "stopped"]

    asyncio.run(run())


def test_appended_requests_are_checked_separately_and_a_new_list_starts_fresh(offline):
    async def run():
        async with preview() as (ws, s):
            first = await s.start(SCROLLS, user=True)
            start = await command(ws)
            more = await s.start("read the screen", user=True)
            assert more["list"][:2] == first["list"] and len(more["list"]) == 3
            await ack(ws, start)
            await ack(ws, await command(ws))
            await asyncio.wait_for(s.list_job, 3)
            assert [t["state"] for t in await s.call("tasks")] == ["done", "done", "stopped"]
            with pytest.raises(MissingKey):
                await s.start("read the screen", user=True)
            fresh = await s.start(SCROLLS, user=True)
            assert set(fresh["list"]).isdisjoint(more["list"])
            await ack(ws, await command(ws))
            await ack(ws, await command(ws))
            await asyncio.wait_for(s.list_job, 3)
            assert [t["state"] for t in await s.call("tasks")][-2:] == ["done", "done"]

    asyncio.run(run())


@pytest.mark.parametrize("disconnect", [True, False])
def test_stop_or_disconnect_does_not_start_the_rest(offline, disconnect):
    async def run():
        async with preview() as (ws, s):
            s.run_instant = AsyncMock(wraps=s.run_instant)
            first = await s.start(SCROLLS + "\nkeep going if one fails", user=True)
            await command(ws)
            job = s.list_job
            if disconnect:
                await ws.close()
            else:
                await s.stop()
                assert [t["state"] for t in await s.call("tasks")] == ["stopped", "stopped"]
        # The socket close handshake can finish just before the hub has
        # cancelled and collected its jobs. The server is now closed too.
        assert job.done() and (job.cancelled() or job.exception() is None)
        assert s.current is None and set(first["list"]) <= s.stopped
        assert s.run_instant.await_count == 1

    asyncio.run(run())


def test_a_dismissed_item_stays_dismissed_and_does_not_shift_the_next_preview(offline):
    async def run():
        async with preview() as (ws, s):
            first = await s.start("1. scroll down\n2. zoom out\n3. scroll up", user=True)
            first_command = await command(ws)
            await send(ws, "task.dismiss", task_id=first["list"][1])
            await until(ws, "task.updated", state="stopped", task_id=first["list"][1])
            await ack(ws, first_command)
            last = await command(ws)
            assert last["line"] == "scroll 64 48 0 -360"
            await ack(ws, last)
            await asyncio.wait_for(s.list_job, 3)
            assert [t["state"] for t in await s.call("tasks")] == ["done", "stopped", "done"]

    asyncio.run(run())


def test_a_preview_cannot_start_or_continue_in_an_acting_session(offline):
    async def run():
        async with preview() as (ws, s):
            with pytest.raises(ValueError, match="mode unavailable"):
                await s.start(SCROLLS, user=True, mode="drive")
            s.mode = "background"
            with pytest.raises(MissingKey):
                await s.start(SCROLLS, user=True, mode="dry-run")
            assert not s.tasks.list() and s.mode == "background"
            s.mode = "dry-run"
            s.run_instant = AsyncMock(wraps=s.run_instant)
            await s.start(SCROLLS, user=True)
            c = await command(ws)
            s.mode = "background"  # simulate a session change between the two starts
            await ack(ws, c)
            await asyncio.wait_for(s.list_job, 3)
            assert s.mode == "background" and s.run_instant.await_count == 1
            assert [t["state"] for t in await s.call("tasks")] == ["done", "stopped"]

    asyncio.run(run())


def test_twenty_previews_fit_and_the_twenty_first_refuses_the_whole_request(offline):
    async def run():
        async with preview() as (ws, s):
            twenty = "\n".join(f"{i}. next tab" for i in range(1, 21))
            with pytest.raises(MissingKey):
                await s.start(twenty + "\n21. next tab", user=True)
            assert not s.tasks.list()
            result = await s.start(twenty, user=True)
            assert len(set(result["list"])) == 20
            for _ in result["list"]:
                c = await command(ws)
                assert c["line"] == "press control+tab"
                await ack(ws, c)
            await asyncio.wait_for(s.list_job, 3)
            assert [t["state"] for t in await s.call("tasks")] == ["done"] * 20

    asyncio.run(run())
